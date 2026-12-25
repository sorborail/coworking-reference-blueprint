# DS-01: API Gateway / BFF (Edge & Security Perimeter)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-01`
* **Версия / Статус:** `1.2` | `Approved`
* **Владелец (Bounded Context):** `Edge & Identity Gateway` (Supporting / Perimeter)
* **Технологический стек:** Go 1.27+, `net/http` (стандартный роутер Go 1.22+ с паттернами) / `chi`, Valkey 8 (`rueidis` с поддержкой Sentinel Failover), Keycloak (OIDC / OAuth2 Authorization Code + PKCE), NATS JetStream (`nats.go` для SSE-стриминга), OpenTelemetry Go SDK (OTel SemConv).
* **Контракты (Принцип API-First / Event-First):**
  * Синхронный контракт (владелец): [`contracts/openapi/bff-openapi.yaml`](../../contracts/openapi/bff-openapi.yaml)
  * Асинхронный контракт (владелец каналов AI ↔ браузер): [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml) — каналы `aiRecommendCmd`, `aiStatusStream`.
  * *Назначение в процессе:* спецификации разрабатываются до реализации и проверяются в CI (`Schemathesis`, `openapi-diff`, `AsyncAPI CLI`) на отсутствие расхождений с кодом (Spec-to-Code Drift Check); кодогенерация не применяется.
* **Связанные ADR:** `ADR-001` (Token Handler BFF Pattern), `ADR-002` (Polyglot Stack), `ADR-005` (Two-Vector Observability), `ADR-008` (Role + Entitlement), `ADR-009` (Thin BFF), `ADR-010` (Victoria Stack).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Клиент, `client`):**
  > **Когда** я открываю веб-приложение коворкинга для бронирования переговорной или проверки баланса, **я хочу** безопасно войти через единую учетную запись и получать актуальные данные о комнатах, бронях и статусе AI-подбора в реальном времени, **чтобы** не вводить пароли повторно и не обновлять страницу вручную в ожидании ответа системы.
* **Security Job (Бизнес-владелец, `business-owner`):**
  > **Когда** фронтенд-приложение (SPA) работает в браузере пользователя, **я хочу**, чтобы JWT-токены (`access_token` и `refresh_token`) никогда не попадали в `localStorage`, `sessionStorage` или JavaScript-код браузера, **чтобы** полностью исключить риск кражи токенов при XSS-атаках.
* **Operational Job (Продуктовая команда, `platform-operator`):**
  > **Когда** экрану «Мои бронирования» или «Умный AI-консьерж» требуются данные сразу из нескольких микросервисов и брокера событий, **я хочу**, чтобы BFF агрегировал ответы и транслировал асинхронные события через SSE, **чтобы** клиентский код оставался простым и не знал о внутренней топологии микросервисов и NATS.

### 1.2. Границы ответственности
* **In Scope (Делает сервис):**
  * Реализация паттерна **OAuth2 Token Handler (Confidential Client)**: проведение Authorization Code Flow + PKCE с Keycloak, хранение токенов в Valkey по непрозрачному `session_id` (`UUIDv7`), выдача и ротация `HttpOnly; Secure; SameSite=Strict` сессионных cookie, прозрачный рефреш протухшего `access_token`.
  * Проксирование запросов от React SPA во внутренние сервисы (`Booking Service`, `Billing Service`) с инъекцией заголовка `Authorization: Bearer <access_token>` и продолжением сквозного W3C `traceparent`, приходящего от SPA.
  * API Composition (агрегация): объединение списка бронирований из `Booking Service` и текущего баланса пользователя из `Billing Service` в единый ответ для дашборда.
  * Трансляция асинхронного прогресса работы AI-консьержа (Очередь 3) из NATS JetStream в браузер по протоколу **Server-Sent Events (SSE)**. Квота AI-подбора и rate limiting в периметре не реализуются: это ответственность `DS-05` (`BR-AI-06`), BFF только пробрасывает отказ `429` (`ADR-009`).
* **Out of Scope (Делегировано соседним контекстам):**
  * Валидация доменных правил бронирования и расчет штрафов (делегировано `DS-02: Booking Service`).
  * Хранение учетных записей, паролей и управление ролями (делегировано `Keycloak`).
  * Прямой вызов внешних LLM или API умных замков (делегировано Rust ACL-адаптерам).
  * Квоты и rate limiting AI-подбора, расчёт цен и штрафов, фильтрация каталога по entitlement (делегировано `DS-02`, `DS-03`, `DS-05`; принцип тонкого периметра — `ADR-009`).

### 1.3. Контекстная диаграмма (C4)
```mermaid
flowchart LR
    SPA["React SPA<br/>(Browser, HttpOnly Cookie,<br/>OTel Web SDK traceparent)"] <-->|"HTTPS / REST + SSE"| BFF

    subgraph BFF ["BFF / API Gateway (Go)"]
        AUTH["Auth & Session Middleware<br/>(Token Handler + PKCE)"]
        COMP["API Composer & Proxy<br/>(Trace Sanitizer)"]
        SSE["SSE Streamer<br/>(AI Progress)"]
        RL["Rate Limiter"]
    end

    AUTH <-->|"OIDC Token / Refresh / JWKS"| KC[("Keycloak")]
    AUTH <-->|"Session & Tokens (UUIDv7)"| Valkey[("Valkey 8<br/>(Standalone / Sentinel)")]
    RL <-->|"Token Bucket"| Valkey

    COMP -->|"REST + Bearer JWT + traceparent"| Booking["Booking Service<br/>(Java 25 GraalVM)"]
    COMP -->|"REST + Bearer JWT + traceparent"| Billing["Billing Service<br/>(Go)"]

    COMP -->|"Pub: external.ai.cmd.recommend"| NATS{{"NATS JetStream"}}
    NATS -->|"Sub: external.ai.evt.*"| SSE
```

---

## 2. Бизнес-логика и доменная модель

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте периметра |
| :--- | :--- |
| **Opaque Session ID** | Криптографически стойкий идентификатор сессии (`UUIDv7` + случайная соль), передаваемый в браузер только через `HttpOnly` cookie и не несущий в себе бизнес-данных. |
| **Token Handler** | Архитектурный паттерн безопасности, при котором BFF берет на себя роль OAuth2 Confidential Client и изолирует токены от браузера. |
| **API Composition** | Паттерн агрегации данных из нескольких микросервисов на уровне шлюза для минимизации количества сетевых запросов со стороны SPA. |
| **SSE Channel** | Однонаправленный HTTP-поток (`text/event-stream`), по которому BFF пушит статусы асинхронной обработки AI-запроса в реальном времени. |

### 2.2. Доменная модель периметра и жизненный цикл сессии

* **Entity `UserSession` (хранится в Valkey в формате JSON / Hash):**
  * `sessionId: UUIDv7` (ключ в Valkey: `session:<sessionId>`).
  * `userId: String` (клеймо `sub` из Keycloak).
  * `roles: []String` (`client`, `supervisor`, `business-owner`, `platform-operator`).
  * `accessToken: String`, `refreshToken: String`.
  * `accessTokenExpiresAt: Instant`, `refreshTokenExpiresAt: Instant`.
* **Transient State `OAuthLoginState` (TTL 5 минут в Valkey):**
  * `state: String`, `codeVerifier: String` (PKCE), `redirectUri: String`.

#### Диаграмма состояний сессии (Session State Machine)
```mermaid
stateDiagram-v2
    [*] --> ANONYMOUS: Вход в SPA без cookie
    ANONYMOUS --> AUTH_PENDING: GET /auth/login (генерация PKCE + state)
    AUTH_PENDING --> ACTIVE: GET /auth/callback (обмен code на токены в Keycloak)
    ACTIVE --> REFRESHING: Запрос API при истечении access_token (< 30с до exp)
    REFRESHING --> ACTIVE: Успешный Refresh Token Grant
    REFRESHING --> EXPIRED: Ошибка рефреша / отзыв сессии в Keycloak
    ACTIVE --> EXPIRED: POST /auth/logout (удаление из Valkey + revoke в KC)
    EXPIRED --> [*]
```

### 2.3. Бизнес-правила и правила безопасности периметра
* **`BR-EDGE-01` (Запрет JWT на клиенте):** BFF ни при каких обстоятельствах не возвращает `access_token` или `refresh_token` в теле JSON-ответов или открытых заголовках. Браузер получает только куку `coworking_sid` с флагами `HttpOnly; Secure; SameSite=Strict; Path=/`.
* **`BR-EDGE-02` (Защита от CSRF):** Все мутирующие запросы от SPA (`POST`, `PUT`, `DELETE`) обязаны содержать кастомный заголовок `X-Requested-With: XMLHttpRequest` (или CSRF-токен, привязанный к сессии), что в связке с `SameSite=Strict` блокирует межсайтовую подделку запросов.
* **`BR-EDGE-03` (Прозрачное обновление токена):** Если до истечения `access_token` осталось менее **30 секунд**, BFF перед проксированием запроса синхронно обновляет пару токенов в Keycloak по `refresh_token` (с распределенной блокировкой в Valkey по `sessionId`, чтобы избежать гонки при параллельных запросах от SPA).
* **`BR-EDGE-04` (Отказоустойчивая агрегация дашборда):** При запросе сводного экрана `GET /api/dashboard` BFF параллельно опрашивает `Booking Service` и `Billing Service`. Если `Billing Service` недоступен или превышает таймаут (500 мс), BFF возвращает список бронирований с флагом `billingDegraded: true` и `balance: null` (Partial Response), не ломая весь экран.
* **`BR-EDGE-05` (Прозрачный проброс доменных отказов):** BFF не переинтерпретирует отказы домена (`403`, `409`, `422`, `429`) и не подменяет их тексты: клиент получает код и тело ошибки от сервиса-владельца. Квота AI-подбора живёт в `DS-05` (`BR-AI-06`), VIP-доступ — в `DS-02` (`BR-04`).
* **`BR-EDGE-06` (Санитизация клиентского контекста трассировки):** BFF принимает W3C заголовок `traceparent` от React SPA (`@opentelemetry/sdk-trace-web`), валидирует его формат и продолжает клиентский распределенный трейс. Если заголовок отсутствует или поврежден, BFF генерирует новый корректный корневой спан, защищая пайплайн телеметрии от некорректных данных.

### 2.4. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Аутентификация Token Handler, агрегация API и SSE-стриминг в BFF

  Scenario: UC-BFF-01 Успешный вход клиента через Keycloak (JTBD: C0; BR-EDGE-01)
    Given пользователь открывает SPA без активной сессионной cookie
    When браузер переходит на "GET /auth/login"
    Then BFF генерирует PKCE code_verifier и state, сохраняет их в Valkey с TTL 5 минут
    And перенаправляет браузер (HTTP 302) на эндпоинт авторизации Keycloak
    When Keycloak возвращает пользователя на "GET /auth/callback?code=...&state=..."
    Then BFF проверяет state, обменивает code на access_token и refresh_token в Keycloak
    And сохраняет токены в Valkey под новым идентификатором UUIDv7
    And устанавливает куку "coworking_sid" с флагами "HttpOnly; Secure; SameSite=Strict" без передачи JWT в теле ответа

  Scenario: UC-BFF-02 Проксирование запроса с прозрачным рефрешем токена и клиентским traceparent (JTBD: C1; BR-EDGE-03, BR-EDGE-06)
    Given у пользователя есть валидная кука "coworking_sid"
    And срок действия access_token в Valkey истекает через 10 секунд
    When React SPA отправляет "POST /api/bookings" с заголовком "X-Requested-With: XMLHttpRequest" и валидным "traceparent" от OTel Web SDK
    Then BFF обновляет токены через Keycloak Refresh Token Grant и перезаписывает их в Valkey
    And создает дочерний спан в рамках полученного от SPA traceId
    And проксирует запрос в Booking Service с новым "Authorization: Bearer <new_jwt>" и обновленным "traceparent"
    And возвращает ответ Booking Service клиенту

  Scenario: UC-BFF-03 Агрегация дашборда при частичной деградации (JTBD: C1, M2; BR-EDGE-04)
    Given клиент авторизован с тарифом STANDARD (`vipAccess: false`)
    And Booking Service отвечает за 20 мс списком из 2 бронирований
    And Billing Service не отвечает в течение таймаута 500 мс
    When SPA запрашивает "GET /api/dashboard"
    Then BFF возвращает HTTP 200 OK со списком из 2 бронирований, "balance": null и "billingDegraded": true

  Scenario: UC-BFF-04 Потоковая доставка статуса работы AI-консьержа через SSE (JTBD: C1; Очередь 3)
    Given пользователь авторизован и открыл SSE-подключение "GET /api/concierge/stream"
    When пользователь отправляет запрос "POST /api/concierge/recommend" с текстом "Нужна тихая комната завтра на час" и клиентским "traceparent"
    Then BFF публикует команду в NATS с correlationId (UUIDv7) и прокинутым "traceparent", не проверяя квоту самостоятельно
    And возвращает HTTP 202 Accepted с correlationId
    And при превышении квоты AI ACL отвечает 429, который BFF пробрасывает без интерпретации (BR-EDGE-05, BR-AI-06)
    When Rust AI Adapter публикует события прогресса в NATS ("analyzing", "recommendation_ready")
    Then BFF мгновенно транслирует их в открытый SSE-поток конкретного пользователя
```

---

## 3. Внешние интерфейсы и контракты

### 3.1. Синхронные API (REST & SSE для React SPA)

* Эталонная спецификация: [`contracts/openapi/bff-openapi.yaml`](../../contracts/openapi/bff-openapi.yaml) — 9 операций (`/auth/login`, `/auth/callback`, `/auth/logout`, `/api/me`, `/api/dashboard`, `/api/bookings`, `/api/bookings/{id}/cancel`, `/api/concierge/recommend`, `/api/concierge/stream`). Владелец контракта — этот документ, потребитель — `DS-07: Web SPA`.

| Метод и путь | Описание | Доступ | Коды ответа |
| :--- | :--- | :--- | :--- |
| `GET /auth/login` | Инициация OAuth2 Authorization Code + PKCE редиректа на Keycloak | Public | `302 Found` |
| `GET /auth/callback` | Обработка коллбэка Keycloak, создание сессии в Valkey, установка cookie | Public | `302 Found`, `400`, `401` |
| `POST /auth/logout` | Удаление сессии из Valkey, отзыв токена в Keycloak, очистка cookie | Authenticated | `204 No Content` |
| `GET /api/me` | Профиль текущего пользователя (`userId`, `name`, `roles`) без токенов | Authenticated | `200 OK`, `401` |
| `GET /api/dashboard` | Агрегированный ответ: доступные комнаты + мои брони + баланс кредитов | Authenticated | `200 OK`, `401` |
| `POST /api/bookings` | Проксирование создания брони в `Booking Service` | Authenticated | `202`, `400`, `403`, `409` |
| `POST /api/bookings/{id}/cancel` | Проксирование отмены брони в `Booking Service` | Authenticated | `200`, `403`, `404`, `422` |
| `POST /api/concierge/recommend` | Запуск асинхронного AI-подбора (квота проверяется в AI ACL, Очередь 3) | Authenticated | `202 Accepted`, `429 Too Many Requests` |
| `GET /api/concierge/stream` | SSE-поток (`text/event-stream`) со статусами и результатом AI-подбора | Authenticated | `200 OK (Stream)`, `401` |

### 3.2. Асинхронные контракты (NATS JetStream — Очередь 3)
* Эталонная спецификация: [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml) — каналы `aiRecommendCmd` (`external.ai.cmd.recommend`) и `aiStatusStream` (`external.ai.evt.status.{userId}`); проверка обратной совместимости схем выполняется в CI (`AsyncAPI CLI`).
* **Публикуемые команды (Produced):**
  * Subject: `external.ai.cmd.recommend` (Stream: `EXTERNAL_INTEGRATIONS`).
  * Заголовки: `traceparent` (прокинутый из SPA), `correlation-id` (`UUIDv7`), `enduser-id` (`sub`), `enduser-role`.
* **Потребляемые события (Consumed — Ephemeral / Per-Replica Subject для SSE):**
  * Subject: `external.ai.evt.status.<userId>` (каждый инстанс BFF подписывается на события активных SSE-клиентов, подключенных именно к этому поду).

---

## 4. Модель хранения и управление данными
* **Хранилище:** **Valkey 8** (в режиме Standalone в `docker-compose` и в режиме **Valkey Sentinel** с 1 Master + 2 Replicas + 3 Sentinels в `Minikube HA`).
* **Ключи и TTL:**
  * `oauth:state:<state>` -> JSON `{codeVerifier, createdAt}`, `TTL = 300s`.
  * `session:<session_uuidv7>` -> JSON `{userId, roles, accessToken, refreshToken, expiresAt}`, `TTL = 28800s` (8 часов, синхронизировано с SSO Session Idle в Keycloak).
  * `lock:refresh:<session_uuidv7>` -> String `"1"`, `TTL = 5s` (мьютекс для защиты от одновременного рефреша токена).
  * `ratelimit:ai:<userId>` -> Счетчик скользящего окна, `TTL = 60s`.

---

## 5. Безопасность и управление доступом
* **Cookie Hardening:** `coworking_sid=<uuidv7>; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=28800`.
* **Защита от CSRF и CORS:** Проверка заголовка `X-Requested-With` на всех небезопасных HTTP-методах (`POST`, `PUT`, `PATCH`, `DELETE`). В политике CORS явно разрешены заголовки `Content-Type`, `X-Requested-With`, `traceparent`, `tracestate`.
* **Защита PII:** В логи и метрики BFF запрещено записывать значения кук, `access_token`, `refresh_token`, `code_verifier` и email пользователя. Для корреляции используется только `enduser.id` (`sub`) и `session.id` (хэш или префикс).

---

## 6. Нефункциональные требования и надежность
* **Целевые показатели (SLI/SLO):**
  * Накладные расходы (overhead) проксирования BFF (`p95`): `< 5 ms` (без учета времени ответа бэкенда).
  * Доступность: `99.95%` (stateless-архитектура, минимум 2 реплики в Minikube).
* **Отказоустойчивость клиентов:**
  * Клиент Valkey (`rueidis`) настроен на автоматическое переключение при failover мастера через Sentinel без разрыва активных пользовательских сессий.
  * Исходящие HTTP-клиенты к `Booking Service` и `Billing Service` имеют жесткие таймауты (`connect: 200ms`, `request: 2s`) и Connection Pooling.
  * Для SSE-соединений реализован периодический `heartbeat` (`: ping

` каждые 15 секунд), чтобы Ingress-контроллер (NGINX) и Linkerd не закрывали idle-соединение по таймауту.

---

## 7. Наблюдаемость — Observability (OpenTelemetry Semantic Conventions)

### 7.1. Вектор А: Бизнес-центричная наблюдаемость (Операционный срез)
* **Бизнес-метрики (OTel Metrics):**

  | Метрика | Тип | Атрибуты (OTel SemConv + Domain) | Связь с JTBD / BR |
  | :--- | :--- | :--- | :--- |
  | `coworking.edge.auth.logins` | Counter | `coworking.auth.outcome` (`success`, `failed`, `refresh_success`) | Core Job (доступность входа) |
  | `coworking.edge.dashboard.degraded` | Counter | `coworking.degraded.service` (`billing`, `booking`) | `BR-EDGE-04` |
  | `coworking.edge.ai.requests` | Counter | `http.response.status_code` (`202`, `429`) | Core Job (проброс AI-запроса) |
  | `coworking.edge.sse.active_connections` | UpDownCounter | `service.instance.id` | Core Job (нагрузка AI-стриминга) |

* **Бизнес-атрибуты в спанах (Span Attributes):**
  * `enduser.id` (`sub`), `enduser.role`, `coworking.session.id` (обезличенный ID), `coworking.ai.correlation_id`.
* **Операционные алерты (Business SLO):**
  * Доля неудачных попыток входа или рефреша токена (`coworking.auth.outcome="failed"`) превышает `2%` за 5 минут (индикатор проблем с Keycloak или Valkey).

### 7.2. Вектор Б: Инженерно-техническая наблюдаемость (Сервисный срез)
* **Трассировка (Browser-to-Backend Tracing — OTel SemConv):**
  * BFF принимает и валидирует W3C `traceparent` от React SPA (`@opentelemetry/sdk-trace-web`), связывая клиентский спан (клик пользователя и сетевой RTT браузера) со своим серверным спаном (`BR-EDGE-06`), и прокидывает контекст дальше в `Booking`, `Billing`, `Keycloak` и `NATS JetStream`.
  * Атрибуты: `http.request.method`, `http.route`, `http.response.status_code`, `db.system.name="valkey"`, `coworking.trace.origin="spa|bff"`.
* **Технические метрики (RED + Runtime):**
  * `http.server.request.duration`, `http.client.request.duration` (по целевым сервисам), `go.goroutines`, `go.memory.used`.
* **Логирование:** Структурированный JSON (`log/slog` в Go) с полями `time`, `level`, `service.name="bff-gateway"`, `trace_id`, `span_id`, `http.route`, `msg`.

---

## 8. Стратегия тестирования и критерии приемки
* **Unit-тесты (Go `testing` + `httptest`):**
  * Проверка PKCE-генератора, логики рефреша токена за 30 секунд до истечения (включая тест на конкурентные запросы с блокировкой в Valkey), проверка санитизации клиентского `traceparent` (`BR-EDGE-06`), CSRF-фильтра (`BR-EDGE-02`) и частичной деградации дашборда (`BR-EDGE-04`).
* **Интеграционные тесты (`testcontainers-go`):**
  * Поднятие реальных контейнеров **Valkey 8** и **Keycloak** (или OIDC Mock) + **NATS**: сквозная проверка цикла `login -> callback -> cookie -> proxy with Bearer JWT & SPA traceparent -> SSE event delivery`.
* **Definition of Done (DoD):**
  * В браузере (DevTools -> Application -> Storage / Cookies) отсутствуют любые JWT; кука имеет флаги `HttpOnly` и `SameSite=Strict`; сквозной трейс начинается со спана React SPA в браузере и проходит через все микросервисы в Grafana.

---

## 9. Эксплуатация и развертывание
### 9.1. Конфигурация (Environment Variables)

| Переменная | Описание | Default (`compose`) | Default (`k8s` Minikube) |
| :--- | :--- | :--- | :--- |
| `SERVER_PORT` | HTTP-порт BFF | `8080` | `8080` |
| `VALKEY_ADDRS` | Адрес Valkey или список Sentinel | `valkey:6379` | `valkey-sentinel-0:26379,valkey-sentinel-1:26379,valkey-sentinel-2:26379` |
| `VALKEY_SENTINEL_MASTER` | Имя мастера (пусто для standalone) | `""` | `mymaster` |
| `KEYCLOAK_ISSUER_URL` | Внешний/внутренний URL Realm | `http://keycloak:8080/realms/coworking` | `http://keycloak.coworking.svc:8080/realms/coworking` |
| `KEYCLOAK_REALM` | Имя realm | `coworking` | `coworking` |
| `KEYCLOAK_BFF_CLIENT_ID` / `KEYCLOAK_BFF_CLIENT_SECRET` | Конфиденциальный клиент BFF (Authorization Code + PKCE) | `bff-gateway` / демо-секрет | `bff-gateway` / секрет из k8s Secret |
| `BOOKING_SERVICE_URL` | URL сервиса бронирования | `http://booking-service:8080` | `http://booking-service.coworking.svc:8080` |
| `BILLING_SERVICE_URL` | URL сервиса биллинга | `http://billing-service:8080` | `http://billing-service.coworking.svc:8080` |
| `NATS_URL` | Адрес NATS JetStream | `nats://nats:4222` | `nats://nats-0.nats-headless:4222,nats://nats-1.nats-headless:4222,nats://nats-2.nats-headless:4222` |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Адрес OTel Collector | `http://otel-collector:4317` | `http://otel-collector.observability.svc:4317` |

### 9.2. Специфика сборки и запуска (Go & Kubernetes)
* **Сборка образа:** Статически слинкованный бинарник (`CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w"`) в минимальном образе `gcr.io/distroless/static-debian12:nonroot`.
* **Healthchecks:** `GET /healthz` (Liveness) и `GET /readyz` (Readiness — проверка соединения с Valkey и NATS).
* **Совместимость с Linkerd (Очередь 2):** Имя порта в Kubernetes `Service` задается как `http`, добавлена аннотация `config.linkerd.io/proxy-await: "enabled"`. Для SSE-маршрута `/api/concierge/stream` в NGINX Ingress настраивается `proxy_buffering off;` и увеличенный `proxy_read_timeout`.
