# DS-02: Booking Service (Core Subdomain)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-02`
* **Версия / Статус:** `1.1` | `Approved`
* **Владелец (Bounded Context):** `Booking Context` (Core Domain)
* **Технологический стек:** Java 25, Oracle GraalVM (Native Image), Quarkus, Virtual Threads (Project Loom), PostgreSQL 18 (JDBC/Agroal + Hibernate Panache, `UUIDv7`), NATS JetStream (`jnats`), OpenTelemetry (OTel SemConv).
* **Связанные ADR:** `ADR-002` (Polyglot Stack & GraalVM Native), `ADR-003` (NATS JetStream Backbone), `ADR-005` (Two-Vector Observability).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Сотрудник / Резидент коворкинга):**
  > **Когда** мне нужно провести встречу с командой или клиентом, **я хочу** забронировать подходящую свободную переговорную на конкретный временной слот и автоматически получить PIN-код доступа, **чтобы** гарантированно провести встречу без поиска свободных кабинетов и обращения к администратору.
* **Operational Job (Операционный менеджер коворкинга):**
  > **Когда** сотрудники бронируют переговорные «про запас» и отменяют их в последний момент, **я хочу**, чтобы система автоматически применяла штрафную политику возврата кредитов при поздней отмене (< 2 часов до начала), **чтобы** стимулировать осознанное планирование и снизить простой дефицитных комнат.
* **Governance Job (Руководитель / Менеджер):**
  > **Когда** мне требуется провести конфиденциальные переговоры в VIP-зале, **я хочу**, чтобы система ограничивала бронирование VIP-зон только для пользователей с соответствующей ролью, **чтобы** исключить нецелевое занятие представительских переговорных.

### 1.2. Границы ответственности
* **In Scope (Делает сервис):**
  * Управление жизненным циклом агрегата `Booking` (создание, подтверждение оплаты, привязка кода доступа, отмена).
  * Проверка доменных инвариантов: валидация слота, контроль пересечений во времени, проверка прав на `VIP`-комнаты, расчет суммы возврата/штрафа при отмене.
  * Оркестрация саги бронирования (хореография через NATS JetStream) и гарантированная доставка событий через паттерн **Transactional Outbox**.
  * Предоставление актуального расписания доступности комнат и списка бронирований пользователя для BFF.
* **Out of Scope (Делегировано соседним контекстам):**
  * Хранение и списание баланса кредитов пользователя (делегировано `DS-03: Billing Service`).
  * Прямое сетевое взаимодействие с API умных замков и трансляция вендорских протоколов (делегировано `DS-04: SmartLock ACL`).
  * Управление сессиями браузера, OAuth2-потоком с Keycloak и SSE-стримингом (делегировано `DS-01: BFF Gateway`).

### 1.3. Контекстная диаграмма (C4)
```mermaid
flowchart LR
    BFF["Go BFF Gateway<br/>(DS-01)"] -->|"REST + Bearer JWT"| REST_IN["Booking REST Adapter<br/>(@RunOnVirtualThread)"]
    
    subgraph BookingService ["Booking Service (Java 25 GraalVM Native)"]
        REST_IN --> APP["Application Layer<br/>(Use Cases)"]
        NATS_IN["NATS Pull Consumer<br/>(Virtual Threads)"] --> APP
        APP --> DOMAIN["Domain Layer<br/>(Booking Aggregate, Pure Java 25)"]
        APP --> DB_OUT["JDBC Repository + Outbox"]
        OUTBOX["Outbox Relay Worker<br/>(@Scheduled VT)"]
    end

    DB_OUT <-->|"JDBC / Agroal"| PG[("PostgreSQL 18<br/>(bookings, rooms, outbox)")]
    OUTBOX -->|"Pub: domain.booking.*<br/>external.smartlock.cmd.*"| NATS{{"NATS JetStream"}}
    NATS -->|"Sub: domain.billing.*<br/>external.smartlock.evt.*"| NATS_IN
```

---

## 2. Бизнес-логика и доменная модель

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте домена |
| :--- | :--- |
| **Room (Переговорная)** | Помещение коворкинга, доступное для бронирования. Имеет категорию (`STANDARD` или `VIP`), вместимость и базовую ставку в кредитах за 30 минут. |
| **TimeSlot (Слот)** | Непрерывный интервал времени `[start, end)` с дискретностью 30 минут. |
| **Booking (Бронирование)** | Агрегат с идентификатором `UUIDv7`, фиксирующий право конкретного пользователя занять выбранную `Room` в заданный `TimeSlot`. |
| **Credits (Кредиты)** | Внутренняя расчетная единица коворкинга, используемая для оплаты бронирований и расчета штрафов. |
| **Penalty Window (Штрафное окно)** | Период в **120 минут (2 часа)** до времени начала слота (`slot.start`), внутри которого отмена облагается штрафом 50%. |

### 2.2. Доменная модель (DDD) и жизненный цикл

* **Aggregate Root:** `Booking` (`id: UUIDv7`, `userId`, `roomId: UUIDv7`, `roomTier`, `slot`, `totalPrice`, `status`, `accessPin`, `cancellationReason`, `version`).
* **Value Objects (Java `record`):**
  * `BookingId(UUID value)` — строго `UUIDv7` (time-ordered).
  * `UserId(String subject)`, `RoomId(UUID value)`.
  * `TimeSlot(Instant start, Instant end)` — гарантирует `start < end`, кратность 30 минутам и границы длительности.
  * `Credits(BigDecimal amount)` — гарантирует `amount >= 0`, масштаб 2 знака (`RoundingMode.HALF_UP`).
* **Entities:** `Room` (`id: UUIDv7`, `name`, `tier`, `capacity`, `pricePerHalfHour`).

#### Диаграмма состояний (State Machine агрегата `Booking`)
```mermaid
stateDiagram-v2
    [*] --> PENDING_PAYMENT: UC-01 createBooking()
    PENDING_PAYMENT --> CONFIRMED: UC-02 handleCreditsReserved()
    PENDING_PAYMENT --> CANCELLED: UC-03 handleCreditsRejected() [Компенсация]
    CONFIRMED --> ACCESS_READY: UC-04 handlePinGenerated()
    CONFIRMED --> CANCELLED: UC-05 cancelBooking() [Возврат 100% или 50%]
    ACCESS_READY --> CANCELLED: UC-05 cancelBooking() [Возврат + отзыв PIN]
    CANCELLED --> [*]
```

### 2.3. Бизнес-правила и инварианты
* **`BR-01` (Валидность временного слота):** Время начала бронирования `slot.start` должно быть в будущем (минимум на 5 минут позже текущего времени сервера), а границы `start` и `end` должны быть кратны 30 минутам (`:00` или `:30`).
* **`BR-02` (Лимит длительности):** Минимальная длительность бронирования — **30 минут**, максимальная — **240 минут (4 часа)**.
* **`BR-03` (Контроль пересечений / Double Booking):** Для одной комнаты `roomId` не может существовать двух активных бронирований (в статусах `PENDING_PAYMENT`, `CONFIRMED`, `ACCESS_READY`), чьи временные интервалы пересекаются (`existing.start < new.end AND existing.end > new.start`).
* **`BR-04` (Доступ к VIP-комнатам):** Бронирование комнаты с категорией `RoomTier.VIP` разрешено только пользователю, имеющему роль `manager` в JWT-токене. Попытка бронирования пользователем с ролью `employee` отклоняется доменом (`403 Forbidden`).
* **`BR-05` (Политика отмены и штрафов):**
  * Отмена запрещена, если слот уже начался (`currentTime >= slot.start`) или бронь уже в статусе `CANCELLED`.
  * Если до начала слота осталось **120 минут и более** (`Duration.between(currentTime, slot.start).toMinutes() >= 120`), сумма возврата составляет **100%** от `totalPrice` (штраф 0%).
  * Если до начала слота осталось **менее 120 минут**, сумма возврата составляет **50%** от `totalPrice` (удерживается штраф 50%).

### 2.4. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Управление бронированием переговорных комнат

  Scenario: UC-01 Успешное создание запроса на бронирование (BR-01, BR-02, BR-03, BR-04)
    Given пользователь авторизован с ролью "employee"
    And существует свободная комната "Alpha" категории "STANDARD" со ставкой 50 кредитов за 30 минут
    When пользователь отправляет запрос на бронирование комнаты "Alpha" на завтра с "10:00" до "11:30" (90 минут)
    Then система генерирует новый агрегат Booking с идентификатором UUIDv7 и стоимостью 150.00 кредитов
    And агрегат сохраняется в статусе "PENDING_PAYMENT"
    And в таблицу outbox в той же транзакции записывается событие "domain.booking.requested"
    And сервис возвращает HTTP 202 Accepted с идентификатором брони

  Scenario: UC-01a Попытка бронирования VIP-комнаты без роли менеджера (BR-04)
    Given пользователь авторизован с ролью "employee"
    And существует свободная комната "Boardroom" категории "VIP"
    When пользователь пытается забронировать комнату "Boardroom" на корректный слот
    Then доменная модель отклоняет операцию с ошибкой нарушения правила BR-04
    And сервис возвращает HTTP 403 Forbidden без создания записи в БД

  Scenario: UC-01b Конфликт пересечения слотов (BR-03)
    Given комната "Alpha" уже забронирована с "10:00" до "11:00" в статусе "CONFIRMED"
    When другой пользователь пытается забронировать комнату "Alpha" с "10:30" до "11:30"
    Then система отклоняет запрос из-за пересечения интервалов
    And сервис возвращает HTTP 409 Conflict

  Scenario: UC-02 Подтверждение оплаты в рамках саги (Saga Step 2)
    Given существует бронирование в статусе "PENDING_PAYMENT"
    When из NATS JetStream поступает событие "domain.billing.credits_reserved" для этого бронирования
    Then статус бронирования переводится в "CONFIRMED"
    And в таблицу outbox записывается команда "external.smartlock.cmd.generate_pin"

  Scenario: UC-03 Компенсация при нехватке кредитов (Saga Compensation)
    Given существует бронирование в статусе "PENDING_PAYMENT"
    When из NATS JetStream поступает событие "domain.billing.credits_rejected"
    Then статус бронирования переводится в "CANCELLED" с причиной "INSUFFICIENT_FUNDS"
    And слот комнаты "Alpha" снова становится доступным для других пользователей

  Scenario: UC-04 Получение PIN-кода доступа от внешнего адаптера
    Given существует бронирование в статусе "CONFIRMED"
    When из NATS JetStream поступает событие "external.smartlock.evt.pin_generated" с кодом "482910"
    Then в агрегате сохраняется accessPin = "482910"
    And статус бронирования переводится в финальный статус "ACCESS_READY"

  Scenario: UC-05a Отмена бронирования заблаговременно без штрафа (BR-05)
    Given бронирование на сумму 200.00 кредитов начинается в "14:00" и имеет статус "ACCESS_READY"
    When владелец брони отменяет ее в "11:30" (за 150 минут до начала)
    Then статус бронирования меняется на "CANCELLED"
    And рассчитывается сумма возврата 200.00 кредитов (штраф 0.00)
    And в outbox записывается событие "domain.booking.cancelled" с refundAmount = 200.00

  Scenario: UC-05b Поздняя отмена бронирования со штрафом 50% (BR-05)
    Given бронирование на сумму 200.00 кредитов начинается в "14:00" и имеет статус "CONFIRMED"
    When владелец брони отменяет ее в "12:45" (за 75 минут до начала, внутри штрафного окна < 120 мин)
    Then статус бронирования меняется на "CANCELLED"
    And рассчитывается сумма возврата 100.00 кредитов и штраф 100.00 кредитов
    And в outbox записывается событие "domain.booking.cancelled" с refundAmount = 100.00
```

---

## 3. Внешние интерфейсы и контракты

### 3.1. Синхронные API (REST для Go BFF)

| Метод и путь | Описание | Доступ (JWT Role) | Коды ответа |
| :--- | :--- | :--- | :--- |
| `GET /api/v1/rooms` | Список переговорных и свободных слотов на дату (`?date=YYYY-MM-DD`) | `employee`, `manager` | `200 OK` |
| `GET /api/v1/bookings/my` | Список бронирований текущего пользователя (по `sub` из JWT) | `employee`, `manager` | `200 OK` |
| `POST /api/v1/bookings` | Создание новой брони (`roomId`, `start`, `end`) | `employee`, `manager` | `202 Accepted`, `400`, `403`, `409 Conflict` |
| `POST /api/v1/bookings/{id}/cancel` | Отмена бронирования с возвратом по правилу `BR-05` | `employee`, `manager` | `200 OK`, `403`, `404`, `422 Unprocessable` |

### 3.2. Асинхронные контракты (EDA — NATS JetStream)
Все сообщения содержат обязательные NATS Headers по стандарту W3C & OTel: `traceparent`, `tracestate`, `event-id` (`UUIDv7`), `event-type`, `occurred-at` (ISO-8601).

#### Публикуемые сообщения (Produced via Transactional Outbox)
1. **Событие `domain.booking.requested`** (Stream: `DOMAIN_EVENTS`)
   ```json
   {
     "eventId": "019404b8-7c1a-7000-8000-000000000001",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "userId": "keycloak-sub-uuid",
     "roomId": "01940000-0000-7000-8000-000000000010",
     "roomTier": "STANDARD",
     "slotStart": "2026-12-24T10:00:00Z",
     "slotEnd": "2026-12-24T11:30:00Z",
     "totalPrice": 150.00
   }
   ```
2. **Событие `domain.booking.cancelled`** (Stream: `DOMAIN_EVENTS` — потребляется `Billing Service`, `SmartLock ACL` и `Data Mesh NiFi`)
   ```json
   {
     "eventId": "019404b9-1a2b-7000-8000-000000000002",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "userId": "keycloak-sub-uuid",
     "reason": "USER_CANCELLED",
     "originalPrice": 150.00,
     "refundAmount": 75.00,
     "penaltyAmount": 75.00,
     "cancelledAt": "2026-12-24T09:15:00Z"
   }
   ```
3. **Команда `external.smartlock.cmd.generate_pin`** (Stream: `EXTERNAL_INTEGRATIONS` — для `SmartLock ACL`)
   ```json
   {
     "commandId": "019404b8-9f00-7000-8000-000000000003",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "roomId": "01940000-0000-7000-8000-000000000010",
     "validFrom": "2026-12-24T09:50:00Z",
     "validUntil": "2026-12-24T11:35:00Z"
   }
   ```

#### Потребляемые сообщения (Consumed — Shared Durable Pull Consumers)
* `domain.billing.credits_reserved` (Durable: `booking-billing-consumer`) -> вызывает `UC-02`.
* `domain.billing.credits_rejected` (Durable: `booking-billing-consumer`) -> вызывает `UC-03`.
* `external.smartlock.evt.pin_generated` (Durable: `booking-smartlock-consumer`) -> вызывает `UC-04`.

---

## 4. Модель хранения и управление данными
* **СУБД:** PostgreSQL 18 (выделенная база `booking_db`, схема `booking`, паттерн Database per Service).
* **Стратегия идентификаторов (`UUIDv7`):** Все первичные ключи (`rooms.id`, `bookings.id`, `outbox_events.id`) используют **UUIDv7** (RFC 9562), генерируемый на уровне домена (`UuidCreator.getTimeOrderedEpoch()` в Java 25) либо нативной функцией PostgreSQL 18 `uuidv7()` по умолчанию. Это обеспечивает локальность вставок в B-Tree индексах и хронологическую сортировку без дополнительных полей.
* **Таблицы:**
  * `rooms` (`id UUID PRIMARY KEY DEFAULT uuidv7()`, `name VARCHAR(100)`, `tier VARCHAR(20)`, `capacity INT`, `price_per_half_hour NUMERIC(10,2)`).
  * `bookings` (`id UUID PRIMARY KEY`, `user_id VARCHAR(64) NOT NULL`, `room_id UUID NOT NULL REFERENCES rooms(id)`, `room_tier VARCHAR(20) NOT NULL`, `slot_start TIMESTAMPTZ NOT NULL`, `slot_end TIMESTAMPTZ NOT NULL`, `total_price NUMERIC(10,2) NOT NULL`, `status VARCHAR(32) NOT NULL`, `access_pin VARCHAR(16)`, `cancellation_reason VARCHAR(64)`, `created_at TIMESTAMPTZ NOT NULL`, `updated_at TIMESTAMPTZ NOT NULL`, `version BIGINT NOT NULL`).
  * `outbox_events` (`id UUID PRIMARY KEY`, `aggregate_id UUID NOT NULL`, `subject VARCHAR(128) NOT NULL`, `payload JSONB NOT NULL`, `headers JSONB NOT NULL`, `status VARCHAR(16) NOT NULL` [`NEW` | `PUBLISHED`], `created_at TIMESTAMPTZ NOT NULL`).
  * `processed_events` (`event_id UUID PRIMARY KEY`, `consumer_name VARCHAR(64) NOT NULL`, `processed_at TIMESTAMPTZ NOT NULL`).
* **Защита от двойного бронирования (`BR-03`):**
  * Исключающее ограничение PostgreSQL 18 (`EXCLUDE USING gist`) по `room_id WITH =` и `tstzrange(slot_start, slot_end) WITH &&` для записей со статусом `status IN ('PENDING_PAYMENT', 'CONFIRMED', 'ACCESS_READY')`.
* **Транзакционность:** Изменение таблицы `bookings` и вставка в `outbox_events` выполняются в единой ACID-транзакции JDBC.

---

## 5. Безопасность и управление доступом
* **Аутентификация:** Сервис выступает как OAuth2 Resource Server — валидирует подпись входящего Bearer JWT по JWKS-эндпоинту Keycloak.
* **Авторизация:**
  * Идентификатор пользователя извлекается исключительно из клейма `sub` валидированного JWT.
  * Проверка роли `manager` для `RoomTier.VIP` выполняется в доменном слое (`BR-04`).
  * Отмена бронирования разрешена только если `booking.userId == jwt.sub` (либо пользователю с ролью `manager`).
* **Защита PII:** В логах и спанах запрещено выводить email или ФИО пользователя; используется только `enduser.id` (`sub` из Keycloak) и `coworking.booking.id`.

---

## 6. Нефункциональные требования и надежность
* **Целевые показатели (SLI/SLO):**
  * Время холодного старта нативного образа GraalVM 25: `< 80 ms`.
  * Задержка синхронных API (`p95`): `< 30 ms` для чтения, `< 60 ms` для создания брони.
  * Доступность: `99.9%` при развертывании в Minikube (минимум 2 реплики).
* **Идемпотентность:** Перед обработкой любого входящего сообщения из NATS сервис в одной транзакции проверяет/вставляет `event-id` в таблицу `processed_events`. Дубликаты подтверждаются (`ACK`) без повторного изменения состояния агрегата.
* **Управление ресурсами (Bulkhead для Virtual Threads):**
  * Все REST-эндпоинты и консьюмеры NATS выполняются на виртуальных потоках Java 25 (`@RunOnVirtualThread` / `Executors.newVirtualThreadPerTaskExecutor()`).
  * Пул соединений Agroal жестко ограничен (`max-size = 20` на реплику, `acquisition-timeout = 3s`) для защиты PostgreSQL 18 от исчерпания соединений при пиках виртуальных потоков.

---

## 7. Наблюдаемость — Observability (OpenTelemetry Semantic Conventions)
Вся телеметрия строго соответствует спецификации **OpenTelemetry Semantic Conventions** (стандартные атрибуты `http.*`, `db.*`, `messaging.*`, `enduser.*` + доменное пространство имен `coworking.booking.*`).

### 7.1. Вектор А: Бизнес-центричная наблюдаемость (Операционный срез)
* **Бизнес-метрики (OTel Metrics):**

  | Метрика | Тип | Атрибуты (OTel SemConv + Domain) | Связь с JTBD / BR |
  | :--- | :--- | :--- | :--- |
  | `coworking.booking.requests` | Counter | `coworking.room.tier`, `coworking.booking.outcome` (`accepted`, `rejected_vip`, `rejected_conflict`) | Core Job, `BR-03`, `BR-04` |
  | `coworking.booking.saga.completed` | Counter | `coworking.booking.final_status` (`access_ready`, `cancelled_funds`) | Core Job (воронка саги) |
  | `coworking.booking.cancellations` | Counter | `coworking.booking.penalty_applied` (`true`, `false`) | Operational Job, `BR-05` |
  | `coworking.booking.penalties.credits` | Counter | `coworking.room.tier` | Operational Job (`BR-05`) |

* **Бизнес-атрибуты в спанах (Span Attributes):**
  * Стандартные OTel SemConv: `enduser.id` (`sub`), `enduser.role` (`employee` | `manager`).
  * Доменные атрибуты: `coworking.booking.id` (`UUIDv7`), `coworking.room.id`, `coworking.room.tier`, `coworking.booking.penalty_applied`.
* **Операционные алерты (Business SLO):**
  * Конверсия саги из `PENDING_PAYMENT` в `ACCESS_READY` упала ниже `95%` за скользящее окно 10 минут.

### 7.2. Вектор Б: Инженерно-техническая наблюдаемость (Сервисный срез)
* **Трассировка (Tracing — OTel SemConv):**
  * *HTTP Server:* стандартные спаны Quarkus OTel (`http.request.method`, `url.path`, `http.response.status_code`).
  * *Database:* стандартные спаны JDBC (`db.system.name="postgresql"`, `db.namespace="booking_db"`, `db.operation.name`).
  * *Messaging (NATS JetStream):* при публикации из Outbox и чтении в Pull Consumer формируются спаны `PUBLISH` / `PROCESS` с атрибутами OTel Messaging SemConv: `messaging.system="nats"`, `messaging.destination.name` (subject), `messaging.operation.type` (`publish` | `process`), `messaging.message.id` (`eventId`), с прокидыванием `traceparent` через NATS Headers.
* **Технические метрики (RED + Runtime):**
  * `http.server.request.duration` (Histogram), `agroal.active.count`, `coworking.booking.outbox.pending` (Gauge неотправленных записей в `outbox_events`), `process.runtime.jvm.memory.usage` (RSS нативного образа).
* **Логирование:** Структурированный JSON в `stdout` по OTel Log Data Model с корреляцией `trace_id`, `span_id`, `severity_text`, `service.name="booking-service"`, `coworking.booking.id`.

---

## 8. Стратегия тестирования и критерии приемки
* **Unit-тесты (JUnit 5 — без поднятия Quarkus, время прогона < 1 сек):**
  * Покрытие 100% BDD-сценариев и граничных условий `TimeSlot`, `Credits` и `Booking` (`BR-01`..`BR-05`).
* **Интеграционные тесты (`@QuarkusTest` + Testcontainers):**
  * Поднятие контейнеров **PostgreSQL 18** (`postgres:18-alpine`) и **NATS JetStream**: проверка `EXCLUDE USING gist` при конкурентных запросах на виртуальных потоках, проверка атомарности записи в `bookings` + `outbox_events` (с `UUIDv7`) и идемпотентности при дублировании событий из NATS.
* **Native Image Smoke Test:**
  * Сборка нативного бинарника под Oracle GraalVM 25 и прогон smoke-сценариев против нативного контейнера.
* **Definition of Done (DoD):**
  * Все BDD-сценарии (`UC-01`..`UC-05`) автоматизированы и проходят; спаны и метрики соответствуют OTel SemConv и отображаются в Grafana.

---

## 9. Эксплуатация и развертывание
### 9.1. Конфигурация (Environment Variables)

| Переменная | Описание | Default (`compose`) | Default (`k8s` Minikube) |
| :--- | :--- | :--- | :--- |
| `QUARKUS_DATASOURCE_JDBC_URL` | JDBC URL PostgreSQL 18 | `jdbc:postgresql://postgres:5432/booking_db` | `jdbc:postgresql://pg-booking:5432/booking_db` |
| `QUARKUS_DATASOURCE_JDBC_MAX_SIZE` | Макс. размер пула Agroal | `10` | `20` |
| `NATS_URL` | Адрес брокера/кластера NATS | `nats://nats:4222` | `nats://nats-0.nats-headless:4222,nats://nats-1.nats-headless:4222,nats://nats-2.nats-headless:4222` |
| `QUARKUS_OIDC_AUTH_SERVER_URL` | URL Realm в Keycloak | `http://keycloak:8080/realms/coworking` | `http://keycloak.coworking.svc:8080/realms/coworking` |
| `QUARKUS_OTEL_EXPORTER_OTLP_ENDPOINT` | Адрес OTel Collector | `http://otel-collector:4317` | `http://otel-collector.observability.svc:4317` |

### 9.2. Специфика сборки и запуска (GraalVM 25 & Kubernetes)
* **Сборка нативного образа:** Выполняется через Maven профиль `-Pnative` на базе Oracle GraalVM 25 с флагом `-H:+ReportExceptionStackTraces`.
* **Healthchecks (Kubernetes Probes):**
  * Liveness: `GET /q/health/live` (период 10с).
  * Readiness: `GET /q/health/ready` (проверяет соединение с PostgreSQL 18 и NATS JetStream).
* **Совместимость с Linkerd (Очередь 2):** В манифесте `Deployment` имя порта задается как `http` (`containerPort: 8080`), а в шаблон пода заложена аннотация `config.linkerd.io/proxy-await: "enabled"` для ожидания готовности Rust-прокси перед стартом нативного бинарника.
