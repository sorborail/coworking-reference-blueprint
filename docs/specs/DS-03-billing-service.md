# DS-03: Billing Service (Supporting Subdomain)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-03`
* **Версия / Статус:** `1.1` | `Approved`
* **Владелец (Bounded Context):** `Billing & Credits Context` (Supporting Subdomain)
* **Технологический стек:** Go 1.27+, Hexagonal Architecture (`internal/domain`, `internal/app`, `internal/adapters`), PostgreSQL 18 (`pgx/v5`, `UUIDv7`, `NUMERIC`), NATS JetStream (`nats.go` — Shared Durable Pull Consumer + Outbox Relay), OpenTelemetry Go SDK (OTel SemConv).
* **Контракты (Принцип API-First / Event-First):**
  * Синхронный контракт (владелец): [`contracts/openapi/billing-openapi.yaml`](../../contracts/openapi/billing-openapi.yaml)
  * Асинхронный контракт (владелец финансовых событий): [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml) — каналы `creditsReserved`, `creditsRejected`, `creditsRefunded`.
  * *Назначение в процессе:* спецификации разрабатываются до реализации и проверяются в CI (`Schemathesis`, `openapi-diff`, `AsyncAPI CLI`) на отсутствие расхождений с кодом (Spec-to-Code Drift Check); кодогенерация не применяется.
* **Связанные ADR:** `ADR-002` (Polyglot Stack), `ADR-003` (NATS JetStream Backbone), `ADR-005` (Two-Vector Observability), `ADR-008` (Role + Entitlement), `ADR-010` (Victoria Stack).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Клиент, `client`):**
  > **Когда** я бронирую переговорную или отменяю бронь, **я хочу**, чтобы оплата и возврат кредитов происходили автоматически и прозрачно, а мой актуальный баланс и история операций были всегда доступны, **чтобы** не заниматься ручными переводами и быть уверенным в корректности расчетов.
* **Financial Integrity Job (Бизнес-владелец, `business-owner`):**
  > **Когда** в распределенной системе происходят сетевые сбои, повторная доставка сообщений из брокера или параллельные попытки бронирования, **я хочу**, чтобы списание, резервирование и возврат кредитов были строго идемпотентными и исключали уход баланса в отрицательное значение, **чтобы** гарантировать абсолютную финансовую целостность без расхождений в учете.

### 1.2. Границы ответственности
* **In Scope (Делает сервис):**
  * Ведение счетов (кошельков `Wallet`) пользователей в расчетных единицах коворкинга (`Credits`).
  * Атомарное резервирование средств при поступлении события `domain.booking.requested` и публикация результата (`credits_reserved` или `credits_rejected`).
  * Обработка возврата средств (полного или частичного с учетом удержанного штрафа) при поступлении события `domain.booking.cancelled`.
  * Ведение неизменяемого финансового журнала операций (`LedgerEntry`) и предоставление текущего баланса и истории транзакций для BFF.
* **Out of Scope (Делегировано соседним контекстам):**
  * Расчет стоимости бронирования и определение размера штрафа при отмене (делегировано `DS-02: Booking Service` — биллинг доверяет сумме `refundAmount` в доменном событии).
  * Эквайринг реальных банковских карт (в рамках стенда каждому новому пользователю начисляется стартовый лимит кредитов).

### 1.3. Контекстная диаграмма (C4)
```mermaid
flowchart LR
    BFF["Go BFF Gateway<br/>(DS-01)"] -->|"REST + Bearer JWT"| HTTP_IN["HTTP Adapter<br/>(Balance & Ledger API)"]
    
    subgraph BillingService ["Billing Service (Go — Hexagonal)"]
        HTTP_IN --> APP["Application Layer<br/>(Use Cases)"]
        NATS_IN["NATS Pull Consumer<br/>(Durable)"] --> APP
        APP --> DOMAIN["Domain Layer<br/>(Wallet Aggregate & Ledger)"]
        APP --> PG_OUT["Postgres Repository + Outbox"]
        OUTBOX["Outbox Relay Worker"]
    end

    PG_OUT <-->|"pgx / ACID TX"| PG[("PostgreSQL 18<br/>(wallets, ledger_entries, outbox)")]
    OUTBOX -->|"Pub: domain.billing.*"| NATS{{"NATS JetStream"}}
    NATS -->|"Sub: domain.booking.*"| NATS_IN
```

---

## 2. Бизнес-логика и доменная модель

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте домена |
| :--- | :--- |
| **Wallet (Кошелек)** | Счет пользователя (`userId`), хранящий доступный остаток (`availableBalance`) и сумму, заблокированную под неподтвержденные брони (`reservedBalance`). |
| **LedgerEntry (Проводка)** | Неизменяемая (append-only) запись об изменении баланса, привязанная к `bookingId` и `eventId` для аудита и идемпотентности. |
| **Tariff (Тариф)** | Коммерческий план клиента: срок (`Monthly` — 30 дней, `Annual` — 365 дней) и минимальный депозит. Задаёт срок действия прав и скидку на депозит. |
| **Deposit (Депозит)** | Внесённые клиентом кредиты на срок. Лимит клиента равен остатку депозита; истечение блокирует новые брони, но не отменяет подтверждённые (`BR-BIZ-01`, `BR-BIZ-02`). |
| **SupportCase (Обращение)** | Спор или инцидент клиента: категория, причина, вложения, статус и резолюция. Единственный законный путь денежной компенсации (`BR-BIL-07`). |

### 2.2. Доменная модель (DDD) и жизненный цикл операций

* **Aggregate Root:** `Wallet` (`id: UUIDv7`, `userId`, `availableBalance: Decimal`, `reservedBalance: Decimal`, `version: int64`).
* **Entity:** `LedgerEntry` (`id: UUIDv7`, `walletId: UUIDv7`, `bookingId: UUIDv7`, `sourceEventId: UUIDv7`, `operationType`, `amount: Decimal`, `createdAt`).
* **Aggregate Root `Tariff`:** `id: UUIDv7`, `name` (`Monthly` | `Annual`), `termDays` (`30` | `365`), `minDeposit: Decimal`, `depositDiscount` (`0.10` для `Annual`).
* **Aggregate Root `Deposit`:** `id: UUIDv7`, `userId`, `tariffId`, `principal: Decimal`, `remaining: Decimal`, `startsAt`, `validUntil`, `status` (`ACTIVE` | `EXPIRED`).
* **Aggregate Root `SupportCase`:** `id: UUIDv7`, `userId`, `bookingId?`, `category` (`BILLING_DISPUTE` | `ACCESS_ISSUE` | `OTHER`), `reason`, `attachments: []Attachment`, `status` (`OPEN` | `IN_REVIEW` | `RESOLVED` | `REJECTED`), `resolution` (`action`, `amount`, `comment`, `resolvedBy`, `resolvedAt`).
* **OperationType (Enum):** `DEPOSIT_ACTIVATION`, `RESERVE`, `CAPTURE`, `REFUND`, `PENALTY_RETAINED`, `COMPENSATION`.

#### Диаграмма финансовых переходов по бронированию
```mermaid
stateDiagram-v2
    [*] --> CHECKING: Получено domain.booking.requested
    CHECKING --> RESERVED: availableBalance >= totalPrice [Списание -> CAPTURE]
    CHECKING --> REJECTED: availableBalance < totalPrice [Pub: credits_rejected]
    RESERVED --> REFUNDED: Получено domain.booking.cancelled (refundAmount > 0)
    RESERVED --> CLOSED_NO_REFUND: Получено domain.booking.cancelled (refundAmount == 0)
```

### 2.3. Бизнес-правила и инварианты
* **`BR-BIL-01` (Неотрицательность баланса):** Доступный баланс кошелька `availableBalance` ни при каких обстоятельствах не может стать меньше `0.00`.
* **`BR-BIL-02` (Строгая идемпотентность операций):** Повторная доставка любого события из NATS (`domain.booking.requested` или `domain.booking.cancelled` с тем же `eventId`) не должна приводить к повторному списанию или повторному возврату средств.
* **`BR-BIL-03` (Атомарность и блокировка счета):** Все операции изменения баланса выполняются в ACID-транзакции PostgreSQL 18 с пессимистической блокировкой строки кошелька (`SELECT ... FOR UPDATE`) или оптимистической проверкой версии (`version`), исключая двойную трату (Double Spending) при одновременном бронировании двух комнат.
* **`BR-BIL-04` (Обработка возврата и штрафа):** При получении `domain.booking.cancelled` на счет пользователя зачисляется сумма `refundAmount`. Если `penaltyAmount > 0`, в журнале `ledger_entries` фиксируется информационная проводка `PENALTY_RETAINED` для прозрачности выписки пользователя и аналитики Data Mesh.
* **`BR-BIL-05` (Депозит вместо стартового начисления):** Кошелёк клиента пополняется только активацией депозита по тарифу (`DEPOSIT_ACTIVATION`). Стартового начисления вне тарифа нет: лимит равен остатку депозита, и без активного депозита новые брони невозможны (`BR-BIZ-01`).
* **`BR-BIL-06` (Признак VIP по депозиту):** При активации депозита с `principal >= VIP_DEPOSIT_THRESHOLD` (по умолчанию 20 000 кр.) клиент получает `vipAccess = true` на весь срок депозита; признак не пересчитывается по остатку (`BR-BIZ-03`, `ADR-008`). Billing публикует `domain.billing.tariff_activated`, `tariff_changed`, `tariff_expired`.
* **`BR-BIL-07` (Компенсации только через обращение):** Денежная правка вне саги возможна только как резолюция `SupportCase` (`COMPENSATION`) в пределах лимитов оператора: `500` кр. за обращение и `2 000` кр. за календарный месяц. Резолюция фиксирует автора, основание и сумму; проводка ссылается на `caseId` (`BR-BIZ-06`).

### 2.4. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Управление балансом кредитов и финансовыми проводками

  Scenario: UC-BIL-01 Успешное списание кредитов при запросе бронирования (JTBD: O4, C1; BR-BIL-01, BR-BIL-03)
    Given у пользователя "user-1" есть кошелек с доступным балансом 500.00 кредитов
    When из NATS JetStream поступает событие "domain.booking.requested" на сумму 150.00 кредитов для bookingId "B-100"
    Then в одной транзакции PostgreSQL 18 баланс кошелька уменьшается до 350.00 кредитов
    And в таблицу ledger_entries добавляется запись CAPTURE на -150.00 кредитов
    And в таблицу outbox_events записывается событие "domain.billing.credits_reserved"
    And сервис подтверждает (ACK) сообщение в NATS

  Scenario: UC-BIL-02 Отказ в резервировании при нехватке средств (JTBD: O4; BR-BIL-01)
    Given у пользователя "user-1" доступный баланс составляет 80.00 кредитов
    When из NATS JetStream поступает событие "domain.booking.requested" на сумму 150.00 кредитов для bookingId "B-101"
    Then баланс кошелька остается неизменным (80.00 кредитов)
    And в таблицу outbox_events записывается событие "domain.billing.credits_rejected" с причиной "INSUFFICIENT_FUNDS"

  Scenario: UC-BIL-03 Идемпотентная обработка дубликата события из NATS (JTBD: O4; BR-BIL-02)
    Given событие "domain.booking.requested" с eventId "E-555" уже было успешно обработано ранее
    When из NATS JetStream повторно поступает сообщение с eventId "E-555"
    Then сервис обнаруживает eventId "E-555" в таблице processed_events
    And не изменяет баланс кошелька повторно
    And подтверждает (ACK) сообщение в NATS

  Scenario: UC-BIL-04 Частичный возврат кредитов при поздней отмене со штрафом (JTBD: C3, O4; BR-BIL-04)
    Given ранее по бронированию "B-100" было списано 150.00 кредитов
    When из NATS JetStream поступает событие "domain.booking.cancelled" с refundAmount = 75.00 и penaltyAmount = 75.00
    Then доступный баланс кошелька увеличивается на 75.00 кредитов
    And в ledger_entries фиксируются проводки REFUND (+75.00) и PENALTY_RETAINED (75.00)
    And в outbox_events публикуется событие "domain.billing.credits_refunded"

  Scenario: UC-BIL-05 Активация депозита и признак VIP (JTBD: O0, M1; BR-BIL-05, BR-BIL-06)
    Given клиент выбрал тариф "Annual" и внес 50 000 кредитов
    When billing активирует депозит
    Then создается кошелек с балансом 50 000 и проводка DEPOSIT_ACTIVATION
    And публикуется "domain.billing.tariff_activated" с depositPrincipal = 50000 и vipAccess = true
    And при депозите 5 000 кредитов vipAccess остается false

  Scenario: UC-BIL-06 Резолюция обращения и компенсация (JTBD: A1, A2; BR-BIL-07)
    Given оператор открыл обращение "BILLING_DISPUTE" по брони с удержанным штрафом
    When он выносит резолюцию "вернуть 500 кредитов" с основанием "сбой замка"
    Then в ledger_entries добавляется проводка COMPENSATION на +500 с автором и caseId
    And обращение переходит в статус "RESOLVED"
    And резолюция выше лимита 500 за обращение или 2000 за месяц отклоняется с кодом "COMPENSATION_LIMIT_EXCEEDED"

  Scenario: UC-BIL-07 Истечение депозита (JTBD: O0; BR-BIL-05)
    Given срок депозита клиента истек (validUntil < now)
    When клиент пытается создать новую бронь
    Then billing отклоняет резервирование с причиной "DEPOSIT_EXPIRED"
    And уже подтвержденные брони остаются действительными
    And публикуется "domain.billing.tariff_expired" для снятия vipAccess
```

---

## 3. Внешние интерфейсы и контракты

### 3.1. Синхронные API (REST для Go BFF)

* Эталонная спецификация: [`contracts/openapi/billing-openapi.yaml`](../../contracts/openapi/billing-openapi.yaml) — 2 операции (`GET /api/v1/wallets/me`, `POST /api/v1/wallets/{userId}/topup`); потребитель — `DS-01: BFF Gateway` (`GET /api/dashboard`, флаг `billingDegraded`).

| Метод и путь | Описание | Доступ (JWT Role) | Коды ответа |
| :--- | :--- | :--- | :--- |
| `GET /api/v1/tariffs` | Каталог тарифов: срок, минимальный депозит, скидка | `client`, `supervisor` | `200 OK` |
| `POST /api/v1/deposits` | Активация депозита по тарифу; возвращает актуальный entitlement | `client` | `201 Created`, `400`, `403` |
| `GET /api/v1/entitlements/me` | Права клиента: тариф, остаток депозита, `vipAccess`, квота AI | `client` | `200 OK`, `401` |
| `GET /api/v1/wallets/me` | Текущий баланс и последние 20 проводок (`LedgerEntry`) | `client` | `200 OK`, `401` |
| `POST /api/v1/wallets/{userId}/topup` | Пополнение в пределах лимита оператора (демо/тесты) | `supervisor` | `200 OK`, `403`, `404`, `422` |
| `GET /api/v1/support-cases` | Обращения клиента и их статусы | `client`, `supervisor` | `200 OK` |
| `POST /api/v1/support-cases` | Подача обращения: категория, причина, вложения | `client`, `supervisor` | `201 Created`, `400` |
| `POST /api/v1/support-cases/{id}/resolve` | Резолюция оператора «вернуть / отказать» с основанием | `supervisor` | `200 OK`, `403`, `422` |

### 3.2. Асинхронные контракты (EDA — NATS JetStream)
* Эталонная спецификация: [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml) — каналы `bookingRequested`, `bookingCancelled` (потребляемые) и `creditsReserved`, `creditsRejected`, `creditsRefunded` (публикуемые); проверка обратной совместимости схем в CI (`AsyncAPI CLI`).

Все сообщения содержат обязательные NATS Headers: `traceparent`, `tracestate`, `event-id` (`UUIDv7`), `event-type`, `occurred-at`.

#### Потребляемые сообщения (Consumed — Shared Durable Pull Consumer)
* `domain.booking.requested` (Durable: `billing-booking-consumer`) -> запускает `UC-BIL-01` / `UC-BIL-02`.
* `domain.booking.cancelled` (Durable: `billing-booking-consumer`) -> запускает `UC-BIL-04`.

#### Публикуемые сообщения (Produced via Transactional Outbox — Stream: `DOMAIN_EVENTS`)
1. **Событие `domain.billing.credits_reserved`**
   ```json
   {
     "eventId": "019404b8-8a11-7000-8000-000000000011",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "userId": "keycloak-sub-uuid",
     "amount": 150.00,
     "remainingBalance": 350.00
   }
   ```
2. **Событие `domain.billing.credits_rejected`**
   ```json
   {
     "eventId": "019404b8-8a22-7000-8000-000000000012",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "userId": "keycloak-sub-uuid",
     "requestedAmount": 150.00,
     "availableBalance": 80.00,
     "reason": "INSUFFICIENT_FUNDS"
   }
   ```
3. **Событие `domain.billing.credits_refunded`** (потребляется `Data Mesh NiFi` для сверки финансового потока)
   ```json
   {
     "eventId": "019404b9-2b3c-7000-8000-000000000013",
     "bookingId": "019404b8-7c10-7000-8000-000000000000",
     "userId": "keycloak-sub-uuid",
     "refundAmount": 75.00,
     "penaltyRetained": 75.00,
     "newBalance": 425.00
   }
   ```
4. **Событие `domain.billing.tariff_activated`** (потребляется `Booking` и `AI Concierge ACL` для проекции entitlement)
   ```json
   {
     "eventId": "019404ba-0c01-7000-8000-000000000021",
     "userId": "keycloak-sub-uuid",
     "tariff": "Annual",
     "depositPrincipal": 50000.00,
     "validUntil": "2027-12-25T00:00:00Z",
     "vipAccess": true,
     "aiRequestsPerMinute": 20
   }
   ```
5. **Событие `domain.billing.tariff_changed`** — пополнение депозита до порога или смена тарифа; те же поля.
6. **Событие `domain.billing.tariff_expired`** — срок депозита истёк; `vipAccess` снимается, подтверждённые брони остаются.

---

## 4. Модель хранения и управление данными
* **СУБД:** PostgreSQL 18 (выделенная база `billing_db`, схема `billing`, паттерн Database per Service).
* **Стратегия идентификаторов (`UUIDv7`):** Все первичные ключи (`wallets.id`, `ledger_entries.id`, `outbox_events.id`) генерируются как **UUIDv7** (RFC 9562) на уровне домена Go (`google/uuid` `uuid.NewV7()`).
* **Таблицы:**
  * `wallets` (`id UUID PRIMARY KEY`, `user_id VARCHAR(64) UNIQUE NOT NULL`, `available_balance NUMERIC(12,2) NOT NULL CHECK (available_balance >= 0)`, `updated_at TIMESTAMPTZ NOT NULL`, `version BIGINT NOT NULL`).
  * `ledger_entries` (`id UUID PRIMARY KEY`, `wallet_id UUID NOT NULL REFERENCES wallets(id)`, `booking_id UUID NOT NULL`, `source_event_id UUID NOT NULL`, `operation_type VARCHAR(32) NOT NULL`, `amount NUMERIC(12,2) NOT NULL`, `created_at TIMESTAMPTZ NOT NULL`).
  * `outbox_events` (`id UUID PRIMARY KEY`, `aggregate_id UUID NOT NULL`, `subject VARCHAR(128) NOT NULL`, `payload JSONB NOT NULL`, `headers JSONB NOT NULL`, `status VARCHAR(16) NOT NULL`, `created_at TIMESTAMPTZ NOT NULL`).
  * `processed_events` (`event_id UUID PRIMARY KEY`, `consumer_name VARCHAR(64) NOT NULL`, `processed_at TIMESTAMPTZ NOT NULL`).
* **Конкурентность:** При обработке события из NATS выполняется `SELECT * FROM wallets WHERE user_id = $1 FOR UPDATE` внутри транзакции `pgx.Tx`, что сериализует параллельные операции по одному кошельку без конфликтов между репликами сервиса.
* **Таблицы тарифов и депозитов:** `tariffs` (`id UUID PRIMARY KEY`, `name VARCHAR(32)`, `term_days INT`, `min_deposit NUMERIC(12,2)`, `deposit_discount NUMERIC(4,2)`); `deposits` (`id UUID PRIMARY KEY`, `user_id VARCHAR(64) NOT NULL`, `tariff_id UUID NOT NULL REFERENCES tariffs(id)`, `principal NUMERIC(12,2) NOT NULL`, `remaining NUMERIC(12,2) NOT NULL CHECK (remaining >= 0)`, `starts_at TIMESTAMPTZ NOT NULL`, `valid_until TIMESTAMPTZ NOT NULL`, `status VARCHAR(16) NOT NULL`). Один активный депозит на клиента — частичный уникальный индекс по `user_id` где `status = 'ACTIVE'`.
* **Обращения:** `support_cases` (`id UUID PRIMARY KEY`, `user_id VARCHAR(64) NOT NULL`, `booking_id UUID`, `category VARCHAR(32) NOT NULL`, `reason TEXT NOT NULL`, `status VARCHAR(16) NOT NULL`, `resolution_action VARCHAR(16)`, `resolution_amount NUMERIC(12,2)`, `resolution_comment TEXT`, `resolved_by VARCHAR(64)`, `resolved_at TIMESTAMPTZ`, `created_at TIMESTAMPTZ NOT NULL`); `support_case_attachments` (`id UUID PRIMARY KEY`, `case_id UUID NOT NULL REFERENCES support_cases(id)`, `file_name TEXT NOT NULL`, `content_type TEXT NOT NULL`, `size_bytes INT NOT NULL`, `storage_path TEXT NOT NULL`, `created_at TIMESTAMPTZ NOT NULL`). Вложения — до 5 МБ, allowlist типов, хранение 90 дней (`I-7`).

---

## 5. Безопасность и управление доступом
* **Аутентификация:** Валидация Bearer JWT от Keycloak по JWKS для синхронных REST-запросов от BFF.
* **Авторизация:** Пользователь видит только свой кошелек (`user_id == jwt.sub`). Эндпоинт ручного пополнения `/topup` защищен проверкой роли `supervisor` и лимитов компенсаций (`BR-BIL-07`).
* **Защита PII:** В БД и логах хранится только обезличенный `user_id` (`sub` из Keycloak).

---

## 6. Нефункциональные требования и надежность
* **Целевые показатели (SLI/SLO):**
  * Задержка обработки события `domain.booking.requested` (от чтения из NATS до записи в Outbox, `p95`): `< 15 ms`.
  * Доступность: `99.95%` (минимум 2 реплики в Minikube с общим Durable Consumer `billing-booking-consumer`).
* **Идемпотентность:** Уникальный ключ `processed_events(event_id)` + уникальное ограничение на `(booking_id, operation_type)` в `ledger_entries` гарантируют двойную защиту от дублей на уровне приложения и на уровне схемы БД.

---

## 7. Наблюдаемость — Observability (OpenTelemetry Semantic Conventions)

### 7.1. Вектор А: Бизнес-центричная наблюдаемость (Операционный срез)
* **Бизнес-метрики (OTel Metrics):**

  | Метрика | Тип | Атрибуты (OTel SemConv + Domain) | Связь с JTBD / BR |
  | :--- | :--- | :--- | :--- |
  | `coworking.billing.transactions` | Counter | `coworking.billing.operation` (`capture`, `refund`, `rejected`), `coworking.billing.reason` | Core Job, `BR-BIL-01` |
  | `coworking.billing.credits.volume` | Counter | `coworking.billing.operation` (`capture`, `refund`, `penalty_retained`) | Financial Integrity Job |
  | `coworking.billing.idempotency.duplicates` | Counter | `messaging.destination.name` | `BR-BIL-02` |

* **Бизнес-атрибуты в спанах (Span Attributes):**
  * `enduser.id` (`userId`), `coworking.booking.id` (`bookingId`), `coworking.billing.amount`, `coworking.billing.balance_after`.
* **Операционные алерты (Business SLO):**
  * Доля отказов из-за нехватки средств (`operation="rejected"`) превысила `30%` за 15 минут (сигнал продуктовой команде о завышенных тарифах или исчерпании лимитов сотрудников).

### 7.2. Вектор Б: Инженерно-техническая наблюдаемость (Сервисный срез)
* **Трассировка (Tracing — OTel SemConv):**
  * Извлечение `traceparent` из заголовков входящего сообщения NATS (`messaging.system="nats"`, `messaging.operation.type="process"`), создание дочернего спана работы с PostgreSQL 18 (`db.system.name="postgresql"`, `db.namespace="billing_db"`) и сохранение обновленного `traceparent` в `outbox_events.headers`.
* **Технические метрики (RED + Runtime):**
  * `http.server.request.duration`, `db.client.connections.usage` (пул `pgxpool`), `coworking.billing.outbox.pending`, `go.goroutines`.
* **Логирование:** Структурированный JSON (`log/slog`) с полями `time`, `level`, `service.name="billing-service"`, `trace_id`, `span_id`, `coworking.booking.id`, `msg`.

---

## 8. Стратегия тестирования и критерии приемки
* **Unit-тесты (Go `testing`):**
  * Проверка инвариантов агрегата `Wallet` (`BR-BIL-01`, `BR-BIL-04`), округления `Decimal` и граничных условий баланса.
* **Интеграционные тесты (`testcontainers-go`):**
  * Поднятие **PostgreSQL 18** (`postgres:18-alpine`) и **NATS JetStream**: конкурентный запуск 20 горутин с запросами на списание с одного кошелька (проверка `SELECT FOR UPDATE` и защиты от отрицательного баланса) и тест на повторную доставку одного и того же `eventId` (`UC-BIL-03`).
* **Definition of Done (DoD):**
  * Все BDD-сценарии (`UC-BIL-01`..`UC-BIL-07`) покрыты тестами; финансовый журнал сходится с балансами (`wallet.available == Σledger`); сквозной трейс от SPA до `Billing Service` и обратно в `Booking Service` виден в Grafana.
  * Активация депозита публикует entitlement-событие, и `vipAccess` совпадает с правилом порога (`BR-BIL-06`).
  * Компенсация без резолюции обращения невозможна; лимиты оператора проверяются на уровне домена (`BR-BIL-07`).
  * Истёкший депозит блокирует новые брони, но не отменяет подтверждённые.

---

## 9. Эксплуатация и развертывание
### 9.1. Конфигурация (Environment Variables)

| Переменная | Описание | Default (`compose`) | Default (`k8s` Minikube) |
| :--- | :--- | :--- | :--- |
| `SERVER_PORT` | HTTP-порт сервиса | `8080` | `8080` |
| `POSTGRES_DSN` | Строка подключения к PostgreSQL 18 (внешний инстанс на хосте) | `postgres://billing:billing@host.docker.internal:5432/billing_db?sslmode=disable` | вне рамок демо (кластерный PG не поставляется) |
| `NATS_URL` | Адрес брокера/кластера NATS | `nats://nats:4222` | `nats://nats-0.nats-headless:4222,nats://nats-1.nats-headless:4222,nats://nats-2.nats-headless:4222` |
| `KEYCLOAK_JWKS_URL` | JWKS-эндпоинт Keycloak | `http://keycloak:8080/realms/coworking/protocol/openid-connect/certs` | `http://keycloak.coworking.svc:8080/realms/coworking/protocol/openid-connect/certs` |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Адрес OTel Collector | `http://otel-collector:4317` | `http://otel-collector.observability.svc:4317` |

### 9.2. Специфика сборки и запуска (Go & Kubernetes)
* **Сборка образа:** Статически слинкованный бинарник (`CGO_ENABLED=0`) в `gcr.io/distroless/static-debian12:nonroot`.
* **Healthchecks:** `GET /healthz` (Liveness) и `GET /readyz` (Readiness — проверка пула `pgxpool` и соединения с NATS JetStream).
* **Совместимость с Linkerd (Очередь 2):** Имя порта в Kubernetes `Service` задается как `http`, в шаблон пода добавлена аннотация `config.linkerd.io/proxy-await: "enabled"`.
