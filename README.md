# Coworking Reference Blueprint

Эталонная многоязыковая микросервисная архитектура (Reference Architecture), демонстрирующая полный цикл проектирования и разработки современного программного продукта: от бизнес-постановки (**JTBD**, **API-First** и **Design Specifications**) до операционного ядра (**DDD, Hexagonal/Onion, EDA, Zero-Trust**) и аналитического контура (**Data Mesh** на базе **DuckDB**). 
Упрощенный демонстрационный пример с использованием основных современных продуктовых, производственных и архитектурных парадигм и концепций.

---

## Архитектурный обзор

```mermaid
flowchart TB
    User([Пользователь]) --> SPA["React SPA (Без JWT,<br/>OTel Web SDK traceparent)"]
    SPA -->|HttpOnly Cookie| BFF["Go BFF / API Gateway<br/>(Token Handler + SSE)"]
    BFF <-->|OIDC / PKCE| KC[("Keycloak")]
    BFF <-->|Sessions| Valkey[("Valkey 8")]

    BFF -->|REST + JWT| Booking["Booking Service<br/>(Java 25 + GraalVM Native + VT)"]
    BFF -->|REST + JWT| Billing["Billing Service (Go)"]

    Booking <--> NATS{{"NATS JetStream<br/>(Internal & External Streams)"}}
    Billing <--> NATS
    NATS <--> LockACL["SmartLock ACL (Rust)"]
    NATS <--> AI_ACL["AI Concierge ACL (Rust + Cloud LLM)"]

    NATS -->|Domain Events| NiFi["Apache NiFi (Schema & PII Masking)"]
    NiFi -->|Parquet Lake| Bronze[("Bronze Layer (Parquet)")]
    Airflow["Apache Airflow"] --> dbt["dbt Core (dbt-duckdb)"]
    Bronze --> dbt
    dbt <--> DuckDB[("DuckDB (Silver & Gold Marts)")]
```

---

## Технологический стек

| Слой / Компонент | Технологии | Ключевые паттерны |
| :--- | :--- | :--- |
| **Frontend** | React, TypeScript, OTel Web SDK | Thin Client, отсутствие JWT на клиенте, SSE, Browser-to-Backend Tracing |
| **Edge & Identity** | Go, Keycloak, Valkey 8 | Token Handler Pattern, OAuth2 PKCE, Rate Limiting, Partial Response |
| **Core Domain (`Booking`)** | Java 25, Oracle GraalVM Native, Quarkus, Virtual Threads, PostgreSQL 18 (`UUIDv7`) | DDD, Hexagonal/Onion, Transactional Outbox, GIST Exclusion |
| **Supporting (`Billing`)** | Go, PostgreSQL 18 (`UUIDv7`) | Hexagonal, Idempotent Ledger, Saga Choreography |
| **Event Backbone** | NATS JetStream | Durable Pull Consumers, W3C Trace Context в заголовках |
| **External Perimeter** | Rust, Tokio, `async-nats`, `reqwest` | Anti-Corruption Layer (ACL), OpenAI-Compatible Structured Outputs, Fallback |
| **Service Mesh** | Linkerd, Linkerd Viz | Zero-Config mTLS, L7 gRPC/HTTP балансировка |
| **Observability** | OpenTelemetry (SemConv & GenAI), Grafana | Business-Centric & Service-Centric срез в реальном времени |
| **Data Mesh** | Apache NiFi, **DuckDB + Parquet**, dbt Core, Apache Airflow | Data as a Product, Schema Enforcement, PII Masking, Single-Writer OLAP |

**Зафиксированные версии:** Go 1.27 · Java 25 (Oracle GraalVM 25) · Rust 1.99 (Edition 2024) · Node.js 22 · PostgreSQL 18 · Valkey 8 · NATS 2.x (JetStream) · Keycloak 26.x · OTel Collector (contrib) 0.1xx · VictoriaMetrics / VictoriaLogs / VictoriaTraces · Grafana 12.x. Точные теги образов фиксируются в `deploy/compose` (Очередь 1) и дублируются здесь; расхождение с DS и ADR-002 — дефект.

**PostgreSQL не контейнеризуется:** используется локальный экземпляр 18.x на хосте (кластерный/HA-вариант — вне рамок проекта). Контейнеры обращаются к нему через `host.docker.internal:5432`; базы `booking_db`/`billing_db`, роли и seed создаются скриптами `scripts/db/*.sql`. Тесты по-прежнему используют Testcontainers и не затрагивают локальный инстанс.

---

## Навигация по репозиторию

* **[`docs/templates/DS-TEMPLATE.md`](docs/templates/DS-TEMPLATE.md)** — Эталонный 9-раздельный шаблон Design Specification (JTBD + API-First + DDD + BDD + 2-векторный OTel).
* **[`docs/specs/`](docs/specs/)** — Спецификации сервисов (`DS-01`..`DS-05`, `DS-07`) и продукта данных (`DS-06`); каждая — по 9-раздельному шаблону (паспорт, DDD/BDD, NFR, два вектора OTel, DoD, переменные окружения).
* **[`contracts/`](contracts/)** — Единые контракты OpenAPI и AsyncAPI (принцип API-First: контракт разрабатывается до кода, кодогенерация не применяется; drift-проверка `Schemathesis` / `openapi-diff` / `AsyncAPI CLI` подключается к CI в Очереди 1).
* **[`services/`](services/)** — Каркас каталогов микросервисов и фронтенда (наполняется кодом в Очередях 1–3).
* **[`data-platform/`](data-platform/)** — Каркас каталогов Data Mesh: конфигурации NiFi, модели dbt Core (`dbt-duckdb`) и DAG-и Airflow (наполнение — Очередь 4).
* **[`deploy/`](deploy/)** — Инфраструктура: легкий профиль (`compose`) и кластер (`k8s` для Minikube); стенд поднимается в Очереди 1.
* **[`docs/adr/`](docs/adr/)** — Архитектурные спецификации решений — ADR (`ADR-001`..`ADR-010`).
* **[`docs/domain/`](docs/domain/)** — Бизнес-контекст и JTBD сторон, акторы и матрица прав, трассировка «работа → сценарий».
* **[`scripts/check-q0.mjs`](scripts/check-q0.mjs)** — гейт Q0: сверка сценариев с каталогом трассировки, наличие тегов `JTBD`, покрытие правил.
* **Роли в системе:** `client`, `supervisor`, `business-owner`, `platform-operator`; VIP — это `vip_access` entitlement (тариф по сумме депозита), а не роль.

### Матрица контрактов

| Контракт | Владелец (DS) | Потребители | Состав |
| :--- | :--- | :--- | :--- |
| [`contracts/openapi/bff-openapi.yaml`](contracts/openapi/bff-openapi.yaml) | `DS-01` | `DS-07` | 15 операций (`/auth/*`, `/api/*`, тарифы, депозит, обращения) |
| [`contracts/openapi/booking-openapi.yaml`](contracts/openapi/booking-openapi.yaml) | `DS-02` | `DS-01` | 5 операций (`/api/v1/rooms`, `/api/v1/bookings*`, refund-preview) |
| [`contracts/openapi/billing-openapi.yaml`](contracts/openapi/billing-openapi.yaml) | `DS-03` | `DS-01` | 7 операций (кошелёк, тарифы, депозиты, обращения) |
| [`contracts/asyncapi/nats-events.yaml`](contracts/asyncapi/nats-events.yaml) | `DS-01`, `DS-02`, `DS-03`, `DS-06` | `DS-07` (через SSE BFF) | 14 каналов (доменные события, тарифы, команды ACL, AI-прогресс) |

---

## Запуск стенда (Очередь 1)

**Требования:** Docker Desktop, локальный PostgreSQL 18 на хосте (вне compose), `psql` в `PATH`.

```bash
make env        # создать .env из .env.example и поменять пароли
make db-init    # роли booking/billing, базы, схемы, seed (каталог комнат + тарифы)
make up         # Valkey, NATS JetStream, Keycloak, OTel Collector, Grafana
make ps         # статус контейнеров
make probe-otel # готовность OTel Collector (образ distroless, healthcheck снаружи)
make pg-check   # подключение из контейнера к внешнему PostgreSQL
make check      # docker compose config + гейт трассировки Q0
make db-reset   # удалить и пересоздать booking_db/billing_db
```

| Сервис | Адрес на хосте |
| :--- | :--- |
| Keycloak | `http://localhost:8180` (админ из `.env`) |
| Grafana | `http://localhost:3000` (админ из `.env`) |
| NATS JetStream | `nats://localhost:4222`, мониторинг `:8222` |
| OTel Collector | gRPC `:4317`, HTTP `:4318`, health `:13133` |
| PostgreSQL | внешний: `host.docker.internal:5432`, базы `booking_db` и `billing_db` |

PostgreSQL намеренно вне compose: в `postgresql.conf` нужен `listen_addresses = '*'`, в `pg_hba.conf` — записи для `192.168.65.0/24` и `172.16.0.0/12` с `scram-sha-256`. Проверка сквозного пути: `make pg-check`.

**Keycloak:** realm `coworking`, роли `client` / `supervisor` / `business-owner` / `platform-operator`, конфиденциальный клиент `bff-gateway` (Authorization Code + PKCE S256, password grant выключен). Realm импортируется из `deploy/compose/keycloak/coworking-realm.json` при старте контейнера; volume для данных Keycloak намеренно не монтируется — `docker compose up -d --force-recreate keycloak` даёт чистое состояние.

| Демо-пользователь | Роль | Назначение |
| :--- | :--- | :--- |
| `client@coworking.local` | `client` | обычный клиент (каталог STANDARD) |
| `vip@coworking.local` | `client` | сценарий VIP: право выдаёт депозит, а не роль |
| `supervisor@coworking.local` | `supervisor` | оператор: брони, компенсации, обращения |
| `owner@coworking.local` | `business-owner` | владелец: бизнес-дашборды (read-only) |

Пароль у всех демо-пользователей — `demo` (только локальный стенд). Секрет клиента BFF — `bff-gateway-demo-secret`; при ротации меняйте синхронно `.env` и `coworking-realm.json`.
## Дорожная карта (Очереди реализации)

* [x] **Очередь 0 (Постановка и контракты):** Структура репозитория, 9-раздельный шаблон DS, пакет спецификаций `DS-01`..`DS-07` (9/9 разделов в каждой) и контракты OpenAPI / AsyncAPI, объявленные владельцами в `DS-01`..`DS-03` и `DS-06`, плюс `ADR-001`..`ADR-010`, 45 BDD-сценариев с привязкой к JTBD и бизнес-контекст с матрицей прав. Проверка: `/blueprint` — Q0 = 100% (6/6), 0 находок по документам и контрактам, гейт `scripts/check-q0.mjs` зелёный.
* [ ] **Очередь 1 (Core MVP):** Базовый стенд (Compose + Minikube HA), React, Go BFF, Java 25 Quarkus Native, Go Billing, Rust SmartLock ACL, OTel.
* [ ] **Очередь 2 (Zero-Trust):** Внедрение Linkerd (прозрачный mTLS и телеметрия L7).
* [ ] **Очередь 3 (AI & SSE):** AI-консьерж на Rust (Cloud LLM Structured JSON) + потоковая доставка статусов через SSE в Go BFF.
* [ ] **Очередь 4 (Data Mesh):** Витрина утилизации комнат и экономики отмен на стеке NiFi -> Parquet -> DuckDB + dbt Core -> Airflow.
