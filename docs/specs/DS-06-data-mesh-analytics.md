# DS-06: Data Mesh Analytics Product (Room Utilization & Cancellation Economics — Очередь 4)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-06`
* **Версия / Статус:** `1.0` | `Approved`
* **Владелец (Data Domain / Product):** `Coworking Operations & Revenue Analytics` (Data Product — Data Mesh)
* **Технологический стек:** Apache NiFi 2.x (Ingestion, Schema Enforcement & PII Masking), Apache Parquet (Bronze Data Lake), DuckDB 1.2+ (Embedded OLAP Engine — Single-Writer), dbt Core (`dbt-duckdb` — Silver/Gold Transformations & Data Quality Tests), Apache Airflow 2.10+ (Orchestration), OpenTelemetry (Pipeline Metrics & Tracing).
* **Контракты (Принцип Event-First / Data-as-a-Product):**
  * Потребляемый асинхронный контракт: [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml)
  * Выходной Data Product Port: SQL/Parquet витрины `gold.dm_room_utilization` и `gold.dm_cancellation_economics` (потребляются BI / Grafana DuckDB Datasource).
* **Связанные ADR:** `ADR-003` (NATS JetStream Backbone), `ADR-004` (UUIDv7 Strategy), `ADR-005` (Two-Vector Observability), `ADR-010` (Victoria Stack).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Бизнес-владелец, `business-owner`):**
  > **Когда** я планирую тарифную сетку и график работы переговорных на следующий квартал, **я хочу** видеть точную почасовую утилизацию комнат по категориям (`STANDARD` vs `VIP`) и долю выручки, потерянной или удержанной на поздних отменах, **чтобы** оптимизировать цены за слот и обосновать расширение или перепрофилирование VIP-зон.
* **Governance & Privacy Job (Продуктовая команда, `platform-operator`):**
  > **Когда** сырые доменные события из операционного контура (`Booking`, `Billing`) попадают в аналитическое хранилище, **я хочу**, чтобы идентификаторы пользователей необратимо хэшировались до записи на диск, а схема событий строго валидировалась на этапе приема, **чтобы** аналитики работали с достоверными витринами без доступа к PII и без падения ночных расчетов из-за «грязных» данных.

### 1.2. Границы ответственности
* **In Scope (Делает контур Data Mesh):**
  * Непрерывная вычитка доменных событий (`domain.booking.*`, `domain.billing.*`) из NATS JetStream через выделенный аналитический Durable Consumer.
  * **Schema Enforcement & PII Masking:** валидация JSON-схемы событий и криптографическое хэширование (`SHA-256 + Pepper`) поля `userId` в Apache NiFi до записи в слой `Bronze`.
  * Сохранение партиционированных иммутабельных файлов **Apache Parquet** (`dt=YYYY-MM-DD/`).
  * Оркестрация инкрементальной трансформации (`Bronze -> Silver -> Gold`) через Apache Airflow + `dbt-duckdb` с соблюдением паттерна **Single-Writer** для файла базы DuckDB.
  * Выполнение автоматических тестов качества данных (`dbt test`: уникальность `booking_id`, отсутствие отрицательных сумм, сверка финансового баланса с `Billing`).
* **Out of Scope (Делегировано соседним контекстам):**
  * Прямое подключение аналитических запросов к операционным БД `booking_db` и `billing_db` в PostgreSQL 18 (строго запрещено во избежание нагрузки на OLTP-ядро).
  * Обработка технических событий периметра (`external.ai.evt.status.*` для SSE) — в Data Mesh попадают только подтвержденные доменные факты из стрима `DOMAIN_EVENTS`.

### 1.3. Архитектурная диаграмма потока данных (Data Mesh Pipeline)
```mermaid
flowchart LR
    NATS{{"NATS JetStream<br/>(Stream: DOMAIN_EVENTS)"}}

    subgraph Ingestion ["1. Ingestion & Privacy Perimeter (Apache NiFi)"]
        NIFI_CONS["NATS JetStream Consumer<br/>(Durable: datamesh-nifi)"]
        NIFI_VAL["ValidateRecord<br/>(JSON Schema Check)"]
        NIFI_PII["UpdateRecord<br/>(SHA-256 + Salt userId)"]
        NIFI_PARQ["PutParquet<br/>(Snappy Compression)"]
    end

    BRONZE[("2. Bronze Lake<br/>(Immutable Parquet<br/>dt=YYYY-MM-DD)")]

    subgraph Transform ["3. Orchestration & OLAP (Airflow + dbt-duckdb)"]
        AF["Apache Airflow DAG<br/>(Hourly / Daily Schedule)"]
        DBT_S["dbt Silver Layer<br/>(Deduplication & SCD2)"]
        DBT_G["dbt Gold Marts<br/>(Utilization & Economics)"]
        DBT_T["dbt Quality Tests<br/>(not_null, unique, reconciliation)"]
    end

    DUCKDB[("4. DuckDB Analytical Store<br/>(Single-Writer + Read-Only Marts)")]
    BI["BI / Grafana Dashboard<br/>(Data Product Consumers)"]

    NATS -->|"Sub: domain.booking.*<br/>Sub: domain.billing.*"| NIFI_CONS
    NIFI_CONS --> NIFI_VAL
    NIFI_VAL -->|"Valid"| NIFI_PII
    NIFI_VAL -.->|"Invalid Schema"| DLQ_LAKE[("Quarantine / DLQ")]
    NIFI_PII --> NIFI_PARQ
    NIFI_PARQ --> BRONZE

    AF -->|"Trigger single-writer task"| DBT_S
    BRONZE -->|"read_parquet()"| DBT_S
    DBT_S --> DBT_G
    DBT_G --> DBT_T
    DBT_G <--> DUCKDB
    DUCKDB -->|"Gold Views / Parquet Export"| BI
```

---

## 2. Бизнес-логика и модель продукта данных

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте Data Product |
| :--- | :--- |
| **Data as a Product** | Принцип Data Mesh, при котором аналитические витрины имеют четкого владельца, SLA свежести, задокументированную схему и встроенные тесты качества. |
| **Bronze / Silver / Gold (Medallion)** | Трехслойная архитектура данных: `Bronze` — сырые маскированные события в Parquet; `Silver` — очищенные и дедуплицированные сущности (`fct_bookings`, `wallet_transactions`); `Gold` — агрегированные бизнес-витрины. |
| **Single-Writer Pattern** | Ограничение архитектуры DuckDB: только один процесс (`dbt run` под управлением Airflow) открывает `.duckdb` файл на запись в конкретный момент времени; потребители читают экспортированные Gold Parquet-файлы или подключаются в режиме `READ_ONLY`. |
| **Cancellation Penalty Rate** | Доля поздних отмен (< 2 часов до начала слота, `BR-05`) в общем объеме отмененных бронирований и сумма удержанных штрафных кредитов. |

### 2.2. Модель витрин данных (Medallion Architecture)

* **Bronze Layer (`data-platform/lake/bronze/<event_type>/dt=YYYY-MM-DD/*.parquet`):**
  * Сырой поток событий: `booking_requested`, `booking_cancelled`, `credits_reserved`, `credits_rejected`, `credits_refunded`.
  * Поле `user_id` заменено на `user_hash` (`SHA-256`), сохранен исходный `event_id` (`UUIDv7`) и временная метка извлечения из UUIDv7 (`event_ts`).
* **Silver Layer (`silver.*` в DuckDB):**
  * `silver.stg_events_dedup`: дедупликация событий по `event_id` (защита от повторной доставки из NATS `At-Least-Once`).
  * `silver.fct_bookings`: полная реконструкция жизненного цикла каждой брони (`booking_id`, `user_hash`, `room_id`, `room_tier`, `slot_start`, `slot_end`, `duration_minutes`, `final_status`, `paid_credits`, `refunded_credits`, `penalty_credits`, `lead_time_minutes`).
* **Gold Layer — Витрины продукта данных (`gold.*` в DuckDB + экспорт в Parquet):**
  1. **`gold.dm_room_utilization` (Витрина утилизации комнат):**
     * Разрезы: `report_date`, `hour_of_day`, `room_id`, `room_tier` (`STANDARD`, `VIP`).
     * Метрики: `total_bookings`, `confirmed_bookings`, `booked_minutes`, `available_minutes`, `utilization_pct`, `net_revenue_credits`.
  2. **`gold.dm_cancellation_economics` (Витрина экономики отмен и саг):**
     * Разрезы: `report_date`, `room_tier`, `cancellation_reason` (`USER_CANCELLED`, `INSUFFICIENT_FUNDS`).
     * Метрики: `cancelled_count`, `late_cancellations_count` (отмена < 24 ч), `zero_refund_cancellations_count` (отмена < 2 ч), `gross_cancelled_credits`, `refunded_credits`, `retained_penalty_credits` (чистый доход коворкинга от штрафов).

* **Привязка к работам (`business-context.md`):** `gold.dm_room_utilization` закрывает O1 (загрузка, в т.ч. непиковые окна) и O3 (срез `room_tier`), `gold.dm_cancellation_economics` — O2 (поздние отмены и удержания), финансовая сверка `ledger ↔ wallet` — O4. Для M2 (личный расход клиента) используется `silver.fct_bookings` в разрезе `user_hash`.

### 2.3. Бизнес-правила и правила качества данных (Data Quality Rules)
* **`BR-DM-01` (Запрет прямого доступа к OLTP БД):** Контур аналитики получает данные **исключительно** из шины NATS JetStream (`DOMAIN_EVENTS`). Прямые SQL-запросы к PostgreSQL 18 (`Booking` / `Billing`) запрещены.
* **`BR-DM-02` (Необратимое маскирование PII на входе):** Apache NiFi обязан применить одностороннее хэширование `SHA-256` с секретной солью (`PII_HASH_SALT`) к полю `userId` **до** записи файла в слой `Bronze`. Сырой `keycloak-sub-uuid` не должен сохраняться на диске аналитического контура.
* **`BR-DM-03` (Идемпотентность и дедупликация):** Поскольку NATS JetStream гарантирует доставку *At-Least-Once*, модель `silver.stg_events_dedup` обязана отфильтровывать дубликаты по `event_id` (`QUALIFY row_number() OVER (PARTITION BY event_id ORDER BY ingested_at) = 1`).
* **`BR-DM-04` (Финансовая сверка — Cross-Domain Reconciliation):** Автоматический тест `dbt` (`assert_billing_reconciliation.sql`) проверяет, что для каждой завершенной или отмененной брони сумма удержанных кредитов в `Booking` (`total_price - refund_amount`) строго равна чистому списанию в событиях `Billing` (`capture - refund`). При расхождении пайплайн помечается как `FAILED` и блокирует публикацию витрины.
* **`BR-DM-05` (Изоляция записи DuckDB):** Задачи в Airflow DAG объединяются в единый пул `duckdb_writer_pool` со слотом `1` (`pool_slots=1`), гарантируя отсутствие конфликта файловой блокировки DuckDB при параллельных запусках.

### 2.4. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Формирование аналитических витрин утилизации и экономики отмен (Data Mesh)

  Scenario: UC-DM-01 Прием события бронирования и маскирование PII в Apache NiFi (JTBD: O4; BR-DM-01, BR-DM-02)
    Given в стриме NATS "DOMAIN_EVENTS" опубликовано событие "domain.booking.cancelled" с userId "user-uuid-123" и penaltyAmount = 75.00
    When Apache NiFi вычитывает сообщение через consumer "datamesh-nifi"
    Then NiFi валидирует структуру JSON по контракту AsyncAPI
    And заменяет "user-uuid-123" на SHA-256 хэш с солью в поле "user_hash"
    And записывает запись в Parquet-файл слоя Bronze за текущую дату

  Scenario: UC-DM-02 Инкрементальный расчет витрин и финансовая сверка в dbt-duckdb (JTBD: O1, O2, O4; BR-DM-03, BR-DM-04, BR-DM-05)
    Given в слое Bronze накопились события за прошедший час, включая один дубликат с тем же event_id
    When Apache Airflow запускает плановый DAG "coworking_analytics_hourly"
    Then dbt удаляет дубликат по event_id в слое Silver
    And пересчитывает витрины "gold.dm_room_utilization" и "gold.dm_cancellation_economics"
    And успешно проходит тест сверки балансов между событиями Booking и Billing
    And экспортирует актуальные Gold-витрины в Parquet для чтения в Grafana

  Scenario: UC-DM-03 Изоляция битых данных (JTBD: O4; Schema Enforcement)
    Given в брокер по ошибке попало сообщение с отсутствующим обязательным полем "bookingId"
    When Apache NiFi выполняет шаг ValidateRecord
    Then сообщение не попадает в слой Bronze, а перенаправляется в "Quarantine / DLQ"
    And инкрементируется метрика ошибок схемы без остановки обработки валидных событий
```

---

## 3. Внешние интерфейсы и контракты

### 3.1. Входной контракт (NATS JetStream Consumer)
* **Stream:** `DOMAIN_EVENTS`
* **Subjects:** `domain.booking.>`, `domain.billing.>`
* **Consumer:** Durable Pull Consumer `datamesh-nifi-consumer` (`AckPolicy: Explicit`, `DeliverPolicy: All`).

### 3.2. Выходной контракт продукта данных (Data Product Output Port)
* **Формат выдачи:**
  1. Таблицы `gold.dm_room_utilization` и `gold.dm_cancellation_economics` в базе `data-platform/duckdb/coworking_analytics.duckdb`.
  2. Снэпшоты `data-platform/lake/gold/dm_room_utilization.parquet` и `dm_cancellation_economics.parquet` (для zero-lock чтения внешними потребителями и BI).
* **SLA свежести данных (Data Freshness):** обновление каждый час (`@hourly` в Airflow), максимальная задержка отражения события в витрине — **65 минут**.

---

## 4. Модель хранения и управление данными
* **Bronze Layer:** Файловая система / S3-совместимое объектное хранилище (в стенде — локальный том `data-platform/lake/bronze`), формат **Apache Parquet** со сжатием `SNAPPY`, партиционирование по дате события (`dt=YYYY-MM-DD`).
* **Silver & Gold Layers:** **DuckDB 1.2+** (`coworking_analytics.duckdb`) с использованием колоночного векторизованного движка и нативной поддержки типов `UUID` (сортировка по `UUIDv7` без деградации производительности) и `DECIMAL(12,2)`.
* **Политика хранения (Retention):**
  * `Bronze` Parquet-файлы: хранение 365 дней (обеспечивает возможность полного пересчета витрин при изменении бизнес-логики `dbt`).
  * `Quarantine / DLQ`: 30 дней для разбора инцидентов.

---

## 5. Безопасность и управление доступом
* **Изоляция NATS:** Учетная запись NiFi имеет права только на чтение (`Subscribe`) из `domain.booking.>` и `domain.billing.>`. Публикация в операционные стримы запрещена.
* **Криптографическое обезличивание (`BR-DM-02`):** Соль `PII_HASH_SALT` передается в NiFi через Kubernetes `Secret` / `.env` и недоступна аналитикам, работающим с DuckDB.
* **Разграничение доступа к DuckDB:** Файл БД монтируется в режиме `Read-Write` только для контейнера `airflow-worker`, а для контейнера визуализации (`Grafana` / BI) — строго в режиме `Read-Only`.

---

## 6. Нефункциональные требования и надежность
* **Целевые показатели (SLI/SLO):**
  * Время выполнения часового инкрементального DAG (`dbt run` + `dbt test` в DuckDB): `< 10 секунд` на объеме до 1 млн событий.
  * Потребление RAM воркером DuckDB ограничено параметром `SET memory_limit = '1GB'`.
* **Устойчивость к сбоям:** При перезапуске Airflow или NiFi позиция чтения сохраняется в NATS JetStream (`Durable Consumer`), а инкрементальные модели `dbt` (`incremental_strategy='merge'`) гарантируют отсутствие дублей при повторном прогоне DAG.

---

## 7. Наблюдаемость — Observability (Data Observability & OTel)

### 7.1. Вектор А: Бизнес-центричная наблюдаемость (Качество и свежесть данных)
* **Метрики продукта данных (OTel Metrics):**

  | Метрика | Тип | Атрибуты | Связь с JTBD / BR |
  | :--- | :--- | :--- | :--- |
  | `coworking.datamesh.events.ingested` | Counter | `event.type`, `outcome` (`valid`, `quarantined`) | `UC-DM-03` (качество входа) |
  | `coworking.datamesh.freshness.lag_seconds` | Gauge | `mart.name` (`dm_room_utilization`, `dm_cancellation_economics`) | SLA свежести (< 3900 сек) |
  | `coworking.datamesh.dq_tests.failed` | Counter | `test.name` (`reconciliation`, `unique_booking`) | `BR-DM-04` (достоверность) |

* **Операционные алерты (Data SLO):**
  * Отставание свежести витрины (`freshness.lag_seconds`) превысило `4500 секунд` (пропущен часовой запуск Airflow) или сработал `dq_tests.failed > 0`.

### 7.2. Вектор Б: Инженерно-техническая наблюдаемость (Сервисный срез)
* **Трассировка и корреляция:** Apache NiFi сохраняет `trace_id` исходного операционного события в метаданных Parquet-записи, что позволяет при расследовании аномалий в витрине найти конкретный распределенный трейс в Grafana (VictoriaTraces, `ADR-010`).
* **Метрики пайплайна:** Длительность выполнения задач Airflow (`airflow.task.duration`), размер очереди невычитанных событий в консьюмере `datamesh-nifi-consumer` (NATS Consumer Lag).
* **Логирование:** Структурированный JSON-вывод логов `dbt` и Airflow в `stdout` для сбора через OTel Collector / VictoriaLogs.

---

## 8. Стратегия тестирования и критерии приемки
* **Тесты трансформаций (`dbt test`):**
  * Стандартные тесты: `unique` и `not_null` на суррогатные и бизнес-ключи (`booking_id`, `report_date`).
  * Кастомные SQL-тесты: проверка диапазона утилизации (`0 <= utilization_pct <= 100`), проверка правила штрафного окна (`penalty_credits > 0` только при `lead_time_minutes < 120`) и кросс-доменная финансовая сверка (`BR-DM-04`).
* **Интеграционный тест пайплайна:**
  * Прогон эталонного набора JSON-событий через NiFi/скрипт в Parquet -> запуск `dbt build --target test` на временном файле DuckDB -> верификация итоговых цифр в `gold.dm_cancellation_economics`.
* **Definition of Done (DoD):**
  * Все модели `Silver` и `Gold` собираются без ошибок, `dbt test` проходит на 100%, в слое `Bronze` отсутствуют открытые `userId`, а витрины доступны для запросов из Grafana.

---

## 9. Эксплуатация и развертывание
### 9.1. Конфигурация (Environment Variables)

| Переменная | Описание | Default (`compose`) | Default (`k8s` Minikube) |
| :--- | :--- | :--- | :--- |
| `NATS_URL` | Адрес брокера/кластера NATS | `nats://nats:4222` | `nats://nats-0.nats-headless:4222,nats://nats-1.nats-headless:4222,nats://nats-2.nats-headless:4222` |
| `PII_HASH_SALT` | Секретная соль для SHA-256 маскирования | `dev-salt-change-me` | `(из Kubernetes Secret)` |
| `DUCKDB_PATH` | Путь к файлу базы DuckDB | `/data/duckdb/coworking_analytics.duckdb` | `/mnt/analytics/duckdb/coworking_analytics.duckdb` |
| `PARQUET_BRONZE_DIR` | Корневая директория слоя Bronze | `/data/lake/bronze` | `/mnt/analytics/lake/bronze` |
| `AIRFLOW__CORE__EXECUTOR` | Исполнитель задач Airflow | `LocalExecutor` | `KubernetesExecutor` |

### 9.2. Специфика развертывания (Compose & Kubernetes)
* **Профиль `compose` (Очередь 4):** Выделенный профиль `--profile analytics` в `docker-compose.yml` (чтобы при разработке Очереди 1 не тратить RAM на NiFi и Airflow).
* **Профиль `k8s` (Minikube HA):** Общий том `ReadWriteMany` (или закрепление пода Airflow и Read-Only BI на одной ноде через `nodeAffinity`) для доступа к Parquet-озеру и файлу DuckDB.
