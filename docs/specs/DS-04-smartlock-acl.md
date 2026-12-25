# DS-04: SmartLock ACL Adapter (External Integration Perimeter)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-04`
* **Версия / Статус:** `1.0` | `Approved`
* **Владелец (Bounded Context):** `Physical Access ACL` (External Perimeter / Anti-Corruption Layer)
* **Технологический стек:** Rust 1.99 (Edition 2024), Tokio (async runtime), `async-nats` (NATS JetStream Pull Consumer & Publisher), `reqwest` (HTTP-клиент с таймаутами, connection pooling и exponential backoff), `serde` / `serde_json`, `uuid` (`v7`), OpenTelemetry Rust SDK (`opentelemetry`, `tracing-opentelemetry`, OTel SemConv).
* **Связанные ADR:** `ADR-002` (Polyglot Stack & Rust for ACL), `ADR-003` (NATS JetStream Backbone), `ADR-005` (Two-Vector Observability), `ADR-010` (Victoria Stack).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Клиент, `client`):**
  > **Когда** мое бронирование переговорной подтверждено и оплачено, **я хочу**, чтобы система автоматически сгенерировала временный PIN-код для электронного замка на двери комнаты, **чтобы** я мог беспрепятственно открыть переговорную в назначенное время без получения физических ключей или карт на ресепшене.
* **Security & Operational Job (Оператор коворкинга, `supervisor`):**
  > **Когда** пользователь отменяет подтвержденное бронирование, **я хочу**, чтобы его PIN-код доступа был немедленно деактивирован на контроллере замка, **чтобы** исключить несанкционированный доступ в переговорную после отмены брони.
* **Architectural Isolation Job (Продуктовая команда, `platform-operator`):**
  > **Когда** внешний провайдер умных замков использует нестабильный, легаси- или специфический API (с чужими именами полей, кодами ошибок и задержками), **я хочу**, чтобы вся трансляция протоколов, ретраи и обработка сетевых сбоев были изолированы в отдельном легковесном ACL-адаптере на периметре шины, **чтобы** внутреннее доменное ядро (`Booking Service`) оставалось чистым и не зависело от контрактов внешнего вендора.

### 1.2. Границы ответственности
* **In Scope (Делает сервис):**
  * Вычитка интеграционных команд и событий из внешнего периметра NATS JetStream (`external.smartlock.cmd.*` и `domain.booking.cancelled`).
  * **Anti-Corruption Layer (ACL):** трансляция внутренних контрактов (camelCase JSON, `UUIDv7`, ISO-8601 UTC) в формат внешнего провайдера (`SmartLock Vendor API`: snake_case, Unix timestamps, специфические коды комнат) и обратный маппинг ответов.
  * Обеспечение устойчивости к сетевым сбоям внешнего API: таймауты, ограниченные ретраи с экспоненциальной задержкой (Exponential Backoff + Jitter) и управление подтверждениями NATS (`ACK` / `NAK` с задержкой / отправка в Dead Letter Subject).
  * Публикация результата (`external.smartlock.evt.pin_generated` или `external.smartlock.evt.pin_failed`) обратно в NATS JetStream с сохранением W3C `traceparent`.
* **Out of Scope (Делегировано соседним контекстам):**
  * Хранение состояния бронирования и принятие решения о том, когда нужно выдать или отозвать доступ (делегировано `DS-02: Booking Service`).
  * Хранение собственной реляционной БД (адаптер является **stateless**, а идемпотентность обеспечивается ключом `Idempotency-Key` на стороне внешнего API и проверкой дублей в `Booking Service`).

### 1.3. Контекстная диаграмма (C4)
```mermaid
flowchart LR
    NATS{{"NATS JetStream<br/>(EXTERNAL_INTEGRATIONS &<br/>DOMAIN_EVENTS)"}}

    subgraph SmartLockACL ["SmartLock ACL Adapter (Rust + Tokio)"]
        CONSUMER["JetStream Pull Consumer<br/>(async-nats)"]
        TRANSLATOR["ACL Translator<br/>(Domain <-> Vendor DTO)"]
        HTTP_CLIENT["Resilient HTTP Client<br/>(reqwest + Backoff + OTel)"]
        PUBLISHER["JetStream Publisher<br/>(async-nats)"]
    end

    VENDOR["External SmartLock Mock API<br/>(Vendor REST Contract)"]

    NATS -->|"Sub: external.smartlock.cmd.generate_pin<br/>Sub: domain.booking.cancelled"| CONSUMER
    CONSUMER --> TRANSLATOR
    TRANSLATOR <-->|"POST /vendor/v1/access_codes<br/>DELETE /vendor/v1/access_codes/{ext_id}<br/>(Idempotency-Key + traceparent)"| HTTP_CLIENT
    HTTP_CLIENT <-->|"Vendor JSON (snake_case, Unix Epoch)"| VENDOR
    TRANSLATOR --> PUBLISHER
    PUBLISHER -->|"Pub: external.smartlock.evt.pin_generated<br/>Pub: external.smartlock.evt.pin_revoked"| NATS
```

---

## 2. Бизнес-логика и доменная модель

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте ACL |
| :--- | :--- |
| **Anti-Corruption Layer (ACL)** | Защитный слой на границе контекстов, преобразующий модели внешнего поставщика так, чтобы они не «загрязняли» внутреннюю доменную модель. |
| **Access Provisioning** | Процесс выпуска временного 6-значного PIN-кода доступа на контроллере замка для заданного временного окна бронирования. |
| **Vendor Payload** | Специфический формат данных внешнего провайдера замков (например, `hardware_room_code`, `valid_from_epoch`, `pin_digits`). |
| **Dead Letter Subject (DLQ)** | Специальный subject (`external.smartlock.dlq`), куда отправляются сообщения, не прошедшие обработку после исчерпания всех попыток ретрая. |

### 2.2. Модель трансляции (ACL Mapping) и жизненный цикл обработки

Адаптер не хранит долгоживущих агрегатов, но оперирует строгими типизированными структурами Rust (`struct` с `serde`) для разделения внутреннего и внешнего миров:

* **Internal Command (`GeneratePinCommand`):**
  * `commandId: Uuid` (`v7`), `bookingId: Uuid` (`v7`), `roomId: Uuid` (`v7`), `validFrom: DateTime<Utc>`, `validUntil: DateTime<Utc>`.
* **External Vendor Request (`VendorCreatePinRequest`):**
  * `external_ref_id: String` (`bookingId`), `lock_device_id: String` (маппинг `roomId -> hardware_id`), `activate_at_unix: i64`, `expire_at_unix: i64`.
* **External Vendor Response (`VendorCreatePinResponse`):**
  * `vendor_tx_id: String`, `pin_code: String` (6 цифр), `device_status: String`.

#### Диаграмма состояний обработки сообщения (Message Processing Lifecycle)
```mermaid
stateDiagram-v2
    [*] --> RECEIVED: Pull из NATS JetStream
    RECEIVED --> TRANSLATING: Валидация схемы и заголовков (traceparent)
    TRANSLATING --> CALLING_VENDOR: Маппинг в Vendor DTO
    CALLING_VENDOR --> PUBLISHED_OK: HTTP 200/201 -> Pub evt.pin_generated + ACK
    CALLING_VENDOR --> RETRY_WAIT: HTTP 5xx / Timeout (попытка < MAX_RETRIES)
    RETRY_WAIT --> CALLING_VENDOR: Exponential Backoff + Jitter
    CALLING_VENDOR --> SENT_TO_DLQ: HTTP 4xx или исчерпаны ретраи -> Pub evt.pin_failed + DLQ + ACK
    PUBLISHED_OK --> [*]
    SENT_TO_DLQ --> [*]
```

### 2.3. Правила трансляции и надежности периметра
* **`BR-ACL-01` (Изоляция вендорского контракта):** Никакие идентификаторы транзакций вендора (`vendor_tx_id`), коды устройств замков или форматы Unix-времени не пропускаются во внутренние события NATS; наружу публикуется только чистый контракт `external.smartlock.evt.*`.
* **`BR-ACL-02` (Идемпотентность вызовов внешнего API):** При каждом HTTP-запросе на генерацию PIN-кода Rust-адаптер передает заголовок `Idempotency-Key: <commandId>` (или `bookingId`). При ретрае после сетевого таймаута внешний API возвращает ранее созданный PIN без выпуска дубликата.
* **`BR-ACL-03` (Политика ретраев и разграничение ошибок):**
  * Временные сбои (`HTTP 429`, `502`, `503`, `504`, сетевой таймаут > 2 сек) повторяются до **3 раз** с экспоненциальной задержкой (`200ms -> 600ms -> 1800ms` + случайный jitter).
  * Фатальные ошибки контракта (`HTTP 400`, `404` — комната не привязана к замку) не ретраятся: сообщение немедленно отправляется в DLQ, а в шину публикуется `external.smartlock.evt.pin_failed`.
* **`BR-ACL-04` (Обязательный отзыв доступа при отмене):** При получении события `domain.booking.cancelled` адаптер вызывает `DELETE /vendor/v1/access_codes/{bookingId}`. Если код еще не был выпущен (например, отмена произошла до оплаты, `HTTP 404` от вендора), операция считается успешно завершенной (идемпотентное удаление).

### 2.4. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Интеграция с внешним провайдером умных замков через Rust ACL Adapter

  Scenario: UC-ACL-01 Успешная генерация PIN-кода для подтвержденной брони (JTBD: C2; BR-ACL-01, BR-ACL-02)
    Given в стриме "EXTERNAL_INTEGRATIONS" появляется команда "external.smartlock.cmd.generate_pin" для bookingId "B-100"
    And внешний API умных замков доступен и отвечает за 50 мс
    When Rust ACL Adapter вычитывает команду и извлекает заголовок "traceparent"
    Then адаптер преобразует команду в формат Vendor JSON (Unix timestamps)
    And отправляет "POST /vendor/v1/access_codes" с заголовком "Idempotency-Key"
    And получает от вендора JSON с кодом "482910"
    And публикует событие "external.smartlock.evt.pin_generated" с pinCode = "482910" и тем же "traceparent"
    And подтверждает (ACK) исходную команду в NATS JetStream

  Scenario: UC-ACL-02 Устойчивость к кратковременному сбою внешнего API (JTBD: C2; BR-ACL-03)
    Given в стриме появляется команда "external.smartlock.cmd.generate_pin"
    And внешний API при первом вызове возвращает HTTP 503 Service Unavailable, а при втором — HTTP 200 OK с кодом "910234"
    When Rust ACL Adapter обрабатывает команду
    Then адаптер выполняет паузу по алгоритму Exponential Backoff (~200 мс)
    And повторяет запрос с тем же "Idempotency-Key"
    And успешно публикует "external.smartlock.evt.pin_generated" с кодом "910234"

  Scenario: UC-ACL-03 Исчерпание попыток ретрая и отправка в DLQ (JTBD: C2; BR-ACL-03)
    Given внешний API умных замков недоступен (возвращает таймаут на все 3 попытки)
    When Rust ACL Adapter исчерпывает лимит ретраев (MAX_RETRIES = 3)
    Then адаптер пересылает исходное сообщение в "external.smartlock.dlq"
    And публикует событие "external.smartlock.evt.pin_failed" с причиной "VENDOR_UNAVAILABLE"
    And подтверждает (ACK) сообщение в основном стриме, чтобы не блокировать очередь других пользователей

  Scenario: UC-ACL-04 Отзыв PIN-кода при отмене бронирования (JTBD: C3; BR-ACL-04)
    Given бронирование "B-100" было отменено и в NATS опубликовано событие "domain.booking.cancelled"
    When Rust ACL Adapter вычитывает это событие
    Then адаптер отправляет запрос "DELETE /vendor/v1/access_codes/B-100" во внешний API
    And при получении HTTP 200 OK или HTTP 404 Not Found публикует "external.smartlock.evt.pin_revoked"
    And подтверждает (ACK) событие в NATS
```

---

## 3. Внешние интерфейсы и контракты

### 3.1. Асинхронные контракты (NATS JetStream)
Все исходящие сообщения содержат NATS Headers: `traceparent` (прокинутый из входящего сообщения), `tracestate`, `event-id` (`UUIDv7`), `event-type`, `occurred-at`.

#### Потребляемые сообщения (Consumed — Shared Durable Pull Consumers)
1. **`external.smartlock.cmd.generate_pin`** (Stream: `EXTERNAL_INTEGRATIONS`, Durable: `smartlock-cmd-consumer`) -> вызывает `UC-ACL-01`.
2. **`domain.booking.cancelled`** (Stream: `DOMAIN_EVENTS`, Durable: `smartlock-cancel-consumer`) -> вызывает `UC-ACL-04`.

#### Публикуемые сообщения (Produced — Stream: `EXTERNAL_INTEGRATIONS`)
1. **Событие `external.smartlock.evt.pin_generated`**
   ```json
   {
     "eventId": "019404b8-b100-7000-8000-000000000021",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "roomId": "01940000-0000-7000-8000-000000000010",
     "pinCode": "482910",
     "generatedAt": "2026-12-24T09:00:02Z"
   }
   ```
2. **Событие `external.smartlock.evt.pin_failed`**
   ```json
   {
     "eventId": "019404b8-b200-7000-8000-000000000022",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "reason": "VENDOR_UNAVAILABLE",
     "attempts": 3,
     "failedAt": "2026-12-24T09:00:08Z"
   }
   ```
3. **Событие `external.smartlock.evt.pin_revoked`**
   ```json
   {
     "eventId": "019404b9-3c4d-7000-8000-000000000023",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "revokedAt": "2026-12-24T09:15:01Z"
   }
   ```

### 3.2. Внешний HTTP-контракт (`SmartLock Mock API`)
* **Выпуск кода:** `POST /vendor/v1/access_codes`
  * Заголовки: `Content-Type: application/json`, `X-Api-Key: <secret>`, `Idempotency-Key: <uuidv7>`.
  * Тело запроса: `{"external_ref_id": "...", "lock_device_id": "...", "activate_at_unix": 1798105800, "expire_at_unix": 1798112100}`.
* **Отзыв кода:** `DELETE /vendor/v1/access_codes/{external_ref_id}`

---

## 4. Модель хранения и управление данными
* **Состояние:** Сервис является полностью **Stateless** (не имеет собственной БД).
* **Управление очередью и подтверждениями:** Состояние доставки сообщений отслеживается непосредственно брокером **NATS JetStream** через механизм Pull Consumer (`AckPolicy::Explicit`, `max_deliver: 5`, `ack_wait: 15s`).
* **Конфигурационный маппинг комнат:** Соответствие внутренних `roomId` (`UUIDv7`) аппаратным идентификаторам замков (`lock_device_id`) загружается при старте из ConfigMap / JSON-конфига (или детерминированно вычисляется в рамках демо-стенда).

---

## 5. Безопасность и управление доступом
* **Изоляция периметра в NATS:** Учетная запись NATS, используемая `SmartLock ACL Adapter`, имеет права (NATS Authorization / Permissions) на чтение только из `external.smartlock.cmd.*` и `domain.booking.cancelled`, и на публикацию только в `external.smartlock.evt.*` и `external.smartlock.dlq`. Доступ к финансовым событиям `domain.billing.*` запрещен на уровне брокера.
* **Управление секретами:** API-ключ внешнего провайдера (`VENDOR_API_KEY`) передается через переменные окружения / Kubernetes `Secret` и никогда не попадает в логи или спаны трассировки.
* **Защита PII:** В контрактах замков отсутствуют персональные данные пользователей (используется только `bookingId` и `roomId`).

---

## 6. Нефункциональные требования и надежность
* **Целевые показатели (SLI/SLO):**
  * Потребление оперативной памяти (RSS): `< 15 MB` под нагрузкой.
  * Время холодного старта контейнера: `< 20 ms`.
  * Накладные расходы самого адаптера (без учета сети до вендора, `p95`): `< 3 ms`.
* **Конкурентность и Backpressure:**
  * Воркеры на базе `tokio::spawn` с ограничением максимального числа одновременно обрабатываемых сообщений (`Semaphore` на 50 параллельных задач), чтобы не перегрузить внешний API при разгребании накопившейся очереди.
* **Graceful Shutdown:** При получении `SIGTERM` от Kubernetes адаптер прекращает забирать новые батчи из NATS, дожидается завершения текущих HTTP-запросов к замкам и корректно закрывает соединение с брокером (`drain`).

---

## 7. Наблюдаемость — Observability (OpenTelemetry Semantic Conventions)

### 7.1. Вектор А: Бизнес-центричная наблюдаемость (Операционный срез)
* **Бизнес-метрики (OTel Metrics):**

  | Метрика | Тип | Атрибуты (OTel SemConv + Domain) | Связь с JTBD / BR |
  | :--- | :--- | :--- | :--- |
  | `coworking.smartlock.provisions` | Counter | `coworking.smartlock.outcome` (`success`, `failed_vendor`, `failed_dlq`) | Core Job, `BR-ACL-03` |
  | `coworking.smartlock.revocations` | Counter | `coworking.smartlock.outcome` (`revoked`, `already_absent`) | Security Job, `BR-ACL-04` |
  | `coworking.smartlock.retries` | Counter | `http.response.status_code` | `BR-ACL-03` |

* **Бизнес-атрибуты в спанах (Span Attributes):**
  * `coworking.booking.id` (`bookingId`), `coworking.room.id` (`roomId`), `coworking.smartlock.attempts` (количество попыток до успеха).
* **Операционные алерты (Business SLO):**
  * Появление хотя бы одного сообщения в `external.smartlock.dlq` или доля `outcome="failed_vendor"` > `5%` за 5 минут (сигнал деградации внешнего поставщика замков).

### 7.2. Вектор Б: Инженерно-техническая наблюдаемость (Сервисный срез)
* **Трассировка (Tracing — OTel SemConv):**
  * Извлечение `traceparent` из заголовков NATS (`messaging.system="nats"`, `messaging.operation.type="process"`), создание дочернего клиентского HTTP-спана (`http.request.method="POST"`, `server.address`, `http.response.status_code`) с инъекцией `traceparent` в HTTP-заголовок запроса к `SmartLock Mock API`, и последующая инъекция контекста в исходящее событие NATS.
* **Технические метрики (RED + Runtime):**
  * `http.client.request.duration` (время ответа внешнего API замков — p50, p95, p99), `coworking.smartlock.consumer.lag` (количество необработанных сообщений в стриме NATS).
* **Логирование:** Структурированный JSON (`tracing-subscriber` в Rust) с полями `timestamp`, `level`, `service.name="smartlock-acl"`, `trace_id`, `span_id`, `coworking.booking.id`, `message`.

---

## 8. Стратегия тестирования и критерии приемки
* **Unit-тесты (Rust `cargo test`):**
  * Проверка сериализации/десериализации и маппинга моделей (`BR-ACL-01`), расчет интервалов Exponential Backoff, проверка корректности парсинга и инъекции W3C `traceparent`.
* **Интеграционные тесты (`testcontainers-rs` + `wiremock`):**
  * Поднятие реального контейнера **NATS JetStream** и HTTP-мока `wiremock`: эмуляция сценариев `503 -> 503 -> 200` (`UC-ACL-02`), таймаута с проверкой попадания сообщения в `external.smartlock.dlq` (`UC-ACL-03`) и идемпотентного удаления кода (`UC-ACL-04`).
* **Definition of Done (DoD):**
  * Все BDD-сценарии (`UC-ACL-01`..`UC-ACL-04`) проходят; в Grafana виден непрерывный трейс от клика в SPA через Java `Booking Service` и NATS в Rust-адаптер и внешний Mock API.

---

## 9. Эксплуатация и развертывание
### 9.1. Конфигурация (Environment Variables)

| Переменная | Описание | Default (`compose`) | Default (`k8s` Minikube) |
| :--- | :--- | :--- | :--- |
| `NATS_URL` | Адрес брокера/кластера NATS | `nats://nats:4222` | `nats://nats-0.nats-headless:4222,nats://nats-1.nats-headless:4222,nats://nats-2.nats-headless:4222` |
| `VENDOR_API_BASE_URL` | URL внешнего API умных замков | `http://smartlock-mock:8080` | `http://smartlock-mock.coworking.svc:8080` |
| `VENDOR_API_KEY` | Секретный ключ доступа к API вендора | `dev-secret-key` | `(из Kubernetes Secret)` |
| `VENDOR_TIMEOUT_MS` | Таймаут одного HTTP-запроса (мс) | `2000` | `2000` |
| `VENDOR_MAX_RETRIES` | Максимум повторных попыток | `3` | `3` |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Адрес OTel Collector | `http://otel-collector:4317` | `http://otel-collector.observability.svc:4317` |

### 9.2. Специфика сборки и запуска (Rust & Kubernetes)
* **Сборка образа:** Multi-stage `Dockerfile` на базе `rust:1.85-slim` (сборка release-бинарника с LTO) и финальным минимальным образом `gcr.io/distroless/cc-debian12:nonroot` (размер итогового образа ~15–20 МБ).
* **Healthchecks:** Встроенный легковесный HTTP-сервер (`axum` / `hyper`) на порту `8081` для эндпоинтов `/healthz` (Liveness) и `/readyz` (Readiness — проверка активного соединения с NATS JetStream).
* **Совместимость с Linkerd (Очередь 2):** В шаблон пода добавлена аннотация `config.linkerd.io/proxy-await: "enabled"`, чтобы сверхбыстрый Rust-процесс дожидался инициализации `linkerd2-proxy` перед началом вычитки сообщений из NATS и вызовов внешнего HTTP API.
