# Coworking Reference Blueprint

Эталонная полиглотная микросервисная архитектура (Reference Architecture), демонстрирующая полный цикл проектирования и разработки современного программного продукта: от бизнес-постановки (**JTBD**, **API-First** и **Design Specifications**) до операционного ядра (**DDD, Hexagonal/Onion, EDA, Zero-Trust**) и аналитического контура (**Data Mesh** на базе **DuckDB**).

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

---

## Навигация по репозиторию

* **[`docs/templates/DS-TEMPLATE.md`](docs/templates/DS-TEMPLATE.md)** — Эталонный 9-раздельный шаблон Design Specification (JTBD + API-First + DDD + BDD + 2-векторный OTel).
* **[`docs/specs/`](docs/specs/)** — Спецификации сервисов (`DS-01`..`DS-05`) и продукта данных (`DS-06`).
* **[`contracts/`](contracts/)** — Единые контракты OpenAPI и AsyncAPI (принцип API-First: проверка соответствия кода и спецификации в CI без кодогенерации).
* **[`services/`](services/)** — Исходный код микросервисов и фронтенда.
* **[`data-platform/`](data-platform/)** — Конфигурации NiFi, модели dbt Core (`dbt-duckdb`) и DAG-и Airflow.
* **[`deploy/`](deploy/)** — Инфраструктура: легкий профиль (`compose`) и отказоустойчивый кластер (`k8s` для Minikube).

---

## Дорожная карта (Очереди реализации)

* [x] **Очередь 0 (Постановка и контракты):** Структура репозитория, шаблон DS, полный пакет спецификаций `DS-01`..`DS-06` и контракты OpenAPI / AsyncAPI.
* [ ] **Очередь 1 (Core MVP):** Базовый стенд (Compose + Minikube HA), React, Go BFF, Java 25 Quarkus Native, Go Billing, Rust SmartLock ACL, OTel.
* [ ] **Очередь 2 (Zero-Trust):** Внедрение Linkerd (прозрачный mTLS и телеметрия L7).
* [ ] **Очередь 3 (AI & SSE):** AI-консьерж на Rust (Cloud LLM Structured JSON) + потоковая доставка статусов через SSE в Go BFF.
* [ ] **Очередь 4 (Data Mesh):** Витрина утилизации комнат и экономики отмен на стеке NiFi -> Parquet -> DuckDB + dbt Core -> Airflow.
