# DS-07: Web SPA (Thin Client & Browser Telemetry)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-07`
* **Версия / Статус:** `1.1` | `Approved`
* **Владелец (Bounded Context):** `Client Presentation Perimeter` (Frontend / Thin Client)
* **Технологический стек:** React 19, TypeScript 5, Vite, Tailwind CSS, TanStack Query (server-state & polling), OpenTelemetry Web SDK (`@opentelemetry/sdk-trace-web`, `@opentelemetry/instrumentation-fetch`, `W3CTraceContextPropagator`), Nginx (раздача статики и reverse-proxy на `/api`, `/auth` и `/otel`).
* **Контракты (Принцип API-First):**
  * Потребляемый синхронный контракт: [`contracts/openapi/bff-openapi.yaml`](../../contracts/openapi/bff-openapi.yaml)
  * Транзитный асинхронный контракт (доставляется в браузер через SSE BFF): [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml) — канал `external.ai.evt.status.{userId}`.
  * *Назначение в процессе:* Контракт BFF разрабатывается до реализации фронтенда; DTO в `src/api/types.ts` сверяются со схемами контракта в CI (Spec-to-Code Drift Check), кодогенерация не применяется.
* **Связанные ADR:** `ADR-001` (Token Handler BFF Pattern), `ADR-005` (Two-Vector Observability), `ADR-007` (Thin Client SPA Architecture), `ADR-008` (Role + Entitlement), `ADR-009` (Thin BFF), `ADR-010` (Victoria Stack).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Сотрудник / Менеджер коворкинга):**
  > **Когда** мне нужно забронировать переговорную комнату, узнать PIN-код от двери или попросить AI подобрать слот, **я хочу** видеть актуальное расписание, свой баланс кредитов и статусы асинхронных операций в понятном веб-интерфейсе без ручной перезагрузки страницы, **чтобы** управлять бронями за пару кликов.
* **Security & Observability Job (Инженер ИБ / SRE):**
  > **Когда** пользователь работает в браузере, **я хочу**, чтобы фронтенд не хранил токены доступа в JS-памяти/Storage и при этом генерировал W3C `traceparent` при каждом пользовательском действии, **чтобы** исключить кражу сессии при XSS и видеть реальную задержку глазами пользователя (Browser-to-Backend Tracing) в Grafana.

### 1.2. Границы ответственности
* **In Scope (Делает приложение):**
  * Отрисовка 5 экранов: `/login` (вход через SSO), `/tariff` (выбор тарифа и депозита), `/` (дашборд комнат, броней и баланса), `/concierge` (AI-подбор по SSE) и `/support` (обращения клиента).
  * Управление серверным состоянием (кэширование, фоновый поллинг статуса саги бронирования до получения PIN-кода).
  * Поддержка активного соединения `EventSource` (`GET /api/concierge/stream`) для отображения прогресса работы AI-консьержа.
  * Генерация клиентских спанов OpenTelemetry и инъекция `traceparent` в исходящие запросы к BFF.
* **Out of Scope (Делегировано соседним контекстам):**
  * Хранение и обновление OAuth2 токенов, OIDC PKCE-обмен и ротация сессий (делегировано `DS-01: Go BFF`).
  * Валидация бизнес-правил бронирования и расчет штрафов (делегировано `DS-02: Booking Service` — фронтенд лишь показывает UX-подсказку).

### 1.3. Контекстная диаграмма (C4) и слои SPA
```mermaid
flowchart TB
    subgraph Browser ["React SPA (services/web-spa)"]
        PAGES["Pages Layer<br/>(LoginPage, DashboardPage, ConciergePage)"]
        HOOKS["Application / Query Layer<br/>(TanStack Query + useConciergeSSE)"]
        API["Infrastructure API Client<br/>(fetch wrapper + X-Requested-With + credentials:include)"]
        OTEL["OTel Web SDK<br/>(FetchInstrumentation -> W3C traceparent)"]
    end

    PAGES --> HOOKS
    HOOKS --> API
    API --> OTEL
    OTEL -->|"HTTPS + HttpOnly Cookie + traceparent"| BFF["Go BFF Gateway (DS-01)"]
```

---

## 2. Бизнес-логика и доменная модель клиента

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте SPA |
| :--- | :--- |
| **Thin Security Client** | Модель фронтенда без OIDC SDK и JWT: аутентификация определяется исключительно наличием активной `HttpOnly` сессии на BFF (`GET /api/me`). |
| **Saga Polling** | Автоматический опрос `GET /api/dashboard` (раз в 1.5 сек), пока у созданной брони статус `PENDING_PAYMENT` или `CONFIRMED`, до перехода в финальный `ACCESS_READY` (появление PIN-кода) или `CANCELLED`. |
| **Degraded Banner** | Информационное уведомление в шапке дашборда при получении флага `billingDegraded: true` от BFF (`BR-EDGE-04`). |
| **Entitlement (права клиента)** | Тариф, остаток депозита, `vipAccess` и квота AI, полученные от BFF. SPA их только отображает и никогда не вычисляет самостоятельно (`ADR-008`). |
| **Драфт AI-консьержа (AiDraft)** | Черновик брони, собранный по событию `recommendation_ready`; применяется только по явному подтверждению пользователя (кнопка «Подтвердить бронь в 1 клик»). |

### 2.2. Бизнес-правила представления (UI/UX Rules)
* **`BR-SPA-01` (Отсутствие токенов в браузере):** В коде приложения запрещено обращение к `localStorage` и `sessionStorage` для хранения данных авторизации. При получении `HTTP 401` от любого эндпоинта `/api/*` клиент сбрасывает кэш TanStack Query и переводит роутер на `/login`.
* **`BR-SPA-02` (CSRF-заголовок на мутациях):** Единый HTTP-клиент (`src/api/httpClient.ts`) автоматически добавляет `credentials: 'include'` ко всем запросам и заголовок `X-Requested-With: XMLHttpRequest` ко всем методам, отличным от `GET`/`HEAD` (синхронизировано с `BR-EDGE-02`).
* **`BR-SPA-03` (Права и предупреждения):**
  * SPA не фильтрует комнаты по правам: каталог приходит уже отфильтрованным по `vipAccess` (`BR-04`). VIP-комнаты без права не отображаются вовсе; «заблокированная кнопка» как механизм защиты запрещён (`I-1`).
  * При нажатии «Отменить бронь» SPA показывает точную сумму возврата, полученную от сервера (`BR-BIZ-05`), и не считает её локально; при возврате 0% предупреждение явно сообщает об удержании всей суммы.
* **`BR-SPA-05` (Тариф и депозит):** При отсутствии активного депозита SPA показывает экран выбора тарифа (срок, минимальный депозит, скидка) и не даёт перейти к каталогу. Остаток и срок депозита видны в шапке дашборда (`M2`).
* **`BR-SPA-06` (Обращения клиента):** Вложения ограничены 5 МБ и allowlist типов (PNG/JPEG/PDF/TXT/LOG); форма проверяет ограничения до отправки, а статусы обращения («Открыто», «На рассмотрении», «Решено») видны в списке (`I-7`).
* **`BR-SPA-04` (Отображение прогресса AI через SSE):** На странице `/concierge` после отправки запроса `POST /api/concierge/recommend` интерфейс отображает пошаговый индикатор на основе событий из `EventSource` (`analyzing` -> `recommendation_ready` или переход к ручному фильтру при `fallback`).

### 2.3. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Пользовательский интерфейс бронирования и AI-консьержа

  Scenario: UC-SPA-01 Редирект неавторизованного пользователя на вход через BFF (JTBD: C0; BR-SPA-01)
    Given пользователь открывает приложение без активной cookie "coworking_sid"
    When SPA при загрузке вызывает "GET /api/me" и получает HTTP 401
    Then SPA отображает страницу "/login" с кнопкой входа
    When пользователь нажимает "Войти через Keycloak"
    Then браузер выполняет переход на "/auth/login" (полноценный навигационный редирект без XHR/fetch)

  Scenario: UC-SPA-02 Выбор тарифа и активация депозита (JTBD: O0, C0; BR-SPA-05)
    Given клиент вошел впервые и активного депозита нет
    When он открывает экран выбора тарифа и видит "Monthly" (5 000 кр., 30 дней) и "Annual" (50 000 кр., 365 дней, -10%)
    And выбирает "Annual" и подтверждает активацию
    Then SPA вызывает "POST /api/deposits" и получает entitlement с остатком и сроком
    And переходит на дашборд, где в шапке видны остаток и срок депозита
    And при депозите 50 000 клиент видит VIP-комнаты в каталоге (vipAccess = true)

  Scenario: UC-SPA-03 Каталог и фильтры (JTBD: C1; BR-SPA-03)
    Given клиент с активным депозитом открыл дашборд
    When он задает дату "2026-12-26", вместимость "6" и длительность "90 минут"
    Then SPA запрашивает каталог с фильтрами и отображает только подходящие комнаты
    And VIP-комнаты видны только при vipAccess, заблокированных карточек в списке нет
    And при пустом результате показывается "Нет подходящих комнат" без технической ошибки

  Scenario: UC-SPA-04 Создание брони и ожидание PIN-кода в реальном времени (JTBD: C1, C2)
    Given пользователь авторизован на странице "/" (Dashboard)
    When пользователь выбирает комнату "Alpha", слот "10:00 - 11:00" и нажимает "Забронировать"
    Then SPA отправляет "POST /api/bookings" с заголовками "X-Requested-With" и "traceparent" (BR-SPA-02)
    And после получения HTTP 202 показывает карточку брони со статусом "Ожидает оплаты..."
    And автоматически обновляет список до появления статуса "Готово к доступу" и отображения 6-значного PIN-кода

  Scenario: UC-SPA-05 Отмена с суммой возврата (JTBD: C3; BR-SPA-03)
    Given у клиента есть подтвержденная бронь на 200 кредитов
    When он нажимает "Отменить бронь"
    Then SPA получает от сервера сумму возврата и показывает ее до подтверждения
    And при возврате 0% предупреждение явно сообщает об удержании всей суммы
    And после подтверждения карточка брони переходит в статус "Отменена"

  Scenario: UC-SPA-06 Подбор комнаты через AI-консьержа по SSE (JTBD: C1; BR-SPA-04)
    Given пользователь находится на странице "/concierge" и открыто SSE-соединение "/api/concierge/stream"
    When пользователь вводит "Тихая комната завтра на час для 4 человек" и нажимает "Подобрать"
    Then SPA отображает индикатор прогресса по мере получения SSE-событий от BFF
    And после события "recommendation_ready" показывает карточку черновика с кнопкой "Подтвердить бронь в 1 клик"

  Scenario: UC-SPA-07 Подача обращения (JTBD: A2, C3; BR-SPA-06)
    Given клиент не согласен со списанием по отмене
    When он открывает форму обращения, выбирает категорию "Спор по списанию", описывает причину и прикладывает скриншот
    Then SPA отправляет "POST /api/support-cases" и показывает номер обращения и статус "Открыто"
    And при превышении 5 МБ или запрещенном типе файла форма сообщает об ошибке до отправки
    And последующие статусы ("На рассмотрении", "Решено") видны в списке обращений

  Scenario: UC-SPA-08 Деградация биллинга и потеря сессии (JTBD: C1; BR-SPA-01, BR-EDGE-04)
    Given дашборд открыт и поллинг активен
    When BFF возвращает "billingDegraded: true"
    Then SPA показывает плашку о недоступности баланса и продолжает работать с бронями
    And при ответе 401 от любого "/api/*" SPA очищает кэш TanStack Query и переходит на "/login"
```

---

## 3. Внешние интерфейсы и контракты

### 3.1. Синхронные API (потребляемый контракт BFF)
* Эталонная спецификация: [`contracts/openapi/bff-openapi.yaml`](../../contracts/openapi/bff-openapi.yaml) (9 операций; DTO в `src/api/types.ts` обязаны совпадать со схемами контракта).
* Все вызовы идут на относительный путь `/api/...` и `/auth/...` того же origin, с которого загружено SPA (устраняет проблемы с `SameSite=Strict` cookie и preflight CORS).

| Операция контракта | Использование в SPA | Экран |
| :--- | :--- | :--- |
| `GET /auth/login`, `GET /auth/callback` | Полноценная навигация браузера (без XHR) | `/login` |
| `POST /auth/logout` | Выход, очистка кэша TanStack Query | `/` |
| `GET /api/me` | AuthGuard: профиль и роль (`client`/`supervisor`/`business-owner`) | все |
| `GET /api/tariffs`, `POST /api/deposits` | Выбор тарифа и активация депозита | `/tariff` |
| `GET /api/entitlements/me` | Остаток депозита, срок, `vipAccess`, квота AI | `/`, шапка |
| `GET /api/support-cases`, `POST /api/support-cases` | Обращения клиента и их статусы | `/support` |
| `GET /api/dashboard` | Комнаты (уже отфильтрованные по `vipAccess`), брони, баланс, `billingDegraded` | `/` |
| `POST /api/bookings` | Создание брони, ожидание PIN-кода | `/` |
| `POST /api/bookings/{id}/cancel` | Отмена с предупреждением о штрафе | `/` |
| `POST /api/concierge/recommend` | Запуск AI-подбора (202 + `correlationId`) | `/concierge` |
| `GET /api/concierge/stream` | `EventSource` (`text/event-stream`) | `/concierge` |

### 3.2. Асинхронный поток (SSE поверх AsyncAPI-контракта)
* Транспорт в браузер: `EventSource('/api/concierge/stream', { withCredentials: true })` с обработкой именованных событий `status` (`analyzing`, `recommendation_ready`, `fallback`).
* Контракт-источник событий прогресса: [`contracts/asyncapi/nats-events.yaml`](../../contracts/asyncapi/nats-events.yaml) — канал `aiStatusStream` (`external.ai.evt.status.{userId}`). BFF транслирует эти события в браузер без изменения полезной нагрузки (см. `DS-01`, раздел 3.2).

---

## 4. Модель хранения и управление данными
* **Персистентное хранилище в браузере:** Отсутствует (`localStorage` / `IndexedDB` не используются).
* **In-Memory Cache:** Управляется библиотекой **TanStack Query** (`staleTime: 10s`), автоматически инвалидируется при мутациях (`createBooking`, `cancelBooking`) и полностью очищается при `logout`.
* **Фоновое обновление (Saga Polling):** `refetchInterval` включается только при наличии активных броней в статусах `PENDING_PAYMENT` / `CONFIRMED` и отключается после финального статуса.

---

## 5. Безопасность и управление доступом
* **Strict CSP (Content Security Policy):** В `nginx.conf` задаются заголовки `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff` и строгий `Content-Security-Policy` (`default-src 'self'`), минимизирующий вектор XSS.
* **Same-Origin Routing:** За счет проксирования `/api` и `/auth` через Nginx контейнера SPA (в `compose`) или NGINX Ingress (в `Minikube`) браузер работает в едином домене, что позволяет использовать максимально строгую политику `SameSite=Strict` для куки `coworking_sid`.
* **Защита PII:** В спаны и логи браузера запрещено выводить email, ФИО и тело запросов; используются только `enduser.role` и `coworking.booking.id`.

---

## 6. Нефункциональные требования и надежность
* **Целевые показатели (SLI/SLO):**

  | Показатель (SLI) | Цель (SLO) | Способ измерения |
  | :--- | :--- | :--- |
  | Largest Contentful Paint (LCP) | `< 2.5 s` (p75, Fast 3G) | RUM-спан `web.vitals.lcp` из Web SDK |
  | Размер initial JS-бандла | `< 220 KB` (gzip) | бюджет сборки Vite в CI |
  | Отклик интерфейса на действие | `< 100 ms` (p95) | длительность клиентского спана действия |
  | Доля ошибок API на клиенте (5xx) | `< 1%` за 10 минут | `http.response.status_code` в спанах |
  | Доступность статики SPA | `99.9%` | `GET /healthz` Nginx (проверка проб) |

* **Устойчивость и деградация:**
  * Повторные запросы TanStack Query: не более 2 попыток с экспоненциальной задержкой; ответы `4xx` не ретраятся, `401` сразу переводит пользователя на `/login` (`BR-SPA-01`).
  * `EventSource` переподключается автоматически; при событии `fallback` интерфейс предлагает ручной фильтр вместо AI-подбора.
  * При недоступности OTel Collector телеметрия буферизуется `BatchSpanProcessor` с ограничением очереди и не блокирует отрисовку UI.
  * Эксплуатационное требование к поллингу: не более `1 / 1.5 s` на вкладку, автозапуск только для вкладки в фокусе (`document.visibilityState`).

---

## 7. Наблюдаемость — Observability (Browser-to-Backend OTel, SemConv)
### 7.1. Вектор А: Бизнес-центричная наблюдаемость (Операционный срез)
* **Бизнес-метрики (OTel Metrics):**

  | Метрика | Тип | Атрибуты (OTel SemConv + Domain) | Связь с JTBD / BR |
  | :--- | :--- | :--- | :--- |
  | `coworking.spa.booking.funnel` | Counter | `coworking.booking.stage` (`submitted`, `confirmed`, `access_ready`, `cancelled`) | Core Job (воронка брони) |
  | `coworking.spa.ai.recommendations` | Counter | `coworking.ai.outcome` (`recommendation_ready`, `fallback`) | Core Job, `BR-SPA-04` |
  | `coworking.spa.degraded.banner.shown` | Counter | `coworking.degraded.service` (`billing`) | `BR-EDGE-04` / Degraded Banner |
  | `coworking.spa.cancellation.warning.shown` | Counter | `coworking.booking.penalty_applied` (`true`) | `BR-SPA-03`, `BR-05` |

* **Бизнес-атрибуты в спанах (Span Attributes):** `enduser.role`, `coworking.booking.id`, `coworking.room.tier`, `coworking.ui.action` (`create_booking`, `cancel_booking`, `ask_concierge`).
* **Операционные алерты (Business SLO):** конверсия `submitted -> access_ready` ниже `90%` за 15 минут; доля сессий с показанным Degraded Banner выше `5%` за 15 минут.

### 7.2. Вектор Б: Инженерно-техническая наблюдаемость (Сервисный срез)
* **Экспорт телеметрии из браузера:** `@opentelemetry/exporter-trace-otlp-http` отправляет клиентские спаны на `/otel/v1/traces` (проксируется Nginx на `otel-collector:4318`), где настроены CORS-заголовки OTel Collector.
* **Атрибуты клиентских спанов:** `service.name="web-spa"`, `user_agent.original`, `http.request.method`, `url.full`, `http.response.status_code`.
* **Трассировка (Browser-to-Backend):** корневой спан создается на действие пользователя, `FetchInstrumentation` + `W3CTraceContextPropagator` инжектируют `traceparent` в запрос к BFF (`BR-EDGE-06`), дальше контекст продолжается в `bff-gateway -> booking-service -> NATS -> billing-service / smartlock-acl`.
* **Технические метрики:** Web Vitals (`lcp`, `inp`, `cls`) как атрибуты спана загрузки страницы, время выполнения `fetch` (`http.client.request.duration`), ошибки JS как span events (`exception.type`, `exception.message`).
* **Ценность для демонстрации:** В Grafana (VictoriaTraces, `ADR-010`) каждый бизнес-сценарий начинается с корневого спана `web-spa` (показывающего реальное время ожидания пользователем в браузере) и разворачивается в дерево вызовов сервисов.

---

## 8. Стратегия тестирования и критерии приемки
* **Component & Unit тесты (Vitest + React Testing Library):**
  * Проверка того, что VIP-комнаты не отображаются без `vipAccess` (`BR-SPA-03`), что сумма возврата приходит с сервера для всех трёх порогов (`BR-BIZ-05`) и что деградация биллинга показывается плашкой (`billingDegraded: true`).
* **E2E Smoke-тест (Playwright):**
  * Сквозной сценарий: логин через Keycloak -> проверка отсутствия JWT в `localStorage`/`sessionStorage` -> бронирование комнаты -> получение PIN-кода -> отмена брони.
* **Контрактная проверка (Spec-to-Code Drift Check):**
  * `tsc --noEmit` + сверка `src/api/types.ts` со схемами [`contracts/openapi/bff-openapi.yaml`](../../contracts/openapi/bff-openapi.yaml); `openapi-diff` в CI фиксирует несовместимые изменения контракта до мержа.
* **Definition of Done (DoD):**
  * Все BDD-сценарии (`UC-SPA-01`..`UC-SPA-08`) автоматизированы и проходят.
  * В DevTools (Application -> Storage) нет JWT; кука `coworking_sid` помечена `HttpOnly` и `SameSite=Strict`.
  * Сквозной трейс в Grafana начинается со спана `web-spa` и содержит `traceparent` во всех исходящих запросах.
  * SLO из раздела 6 подтверждены на compose-стенде (LCP, бюджет бандла, доля 5xx).
  * Каталог не содержит VIP-комнат при `vipAccess = false`; сумма возврата в диалоге отмены совпадает с расчётом сервера.
  * Форма обращения блокирует файлы > 5 МБ и запрещённые типы до отправки; после отправки статус виден в списке.

---

## 9. Эксплуатация и развертывание
### 9.1. Конфигурация (Environment Variables)

| Переменная | Описание | Default (`compose`) | Default (`k8s` Minikube) |
| :--- | :--- | :--- | :--- |
| `VITE_BFF_BASE_URL` | Базовый путь запросов к BFF (build-time) | `/api` | `/api` |
| `VITE_OTEL_EXPORTER_URL` | OTLP HTTP endpoint для спанов браузера | `/otel/v1/traces` | `/otel/v1/traces` |
| `VITE_SERVICE_NAME` | Значение `service.name` в клиентских спанах | `web-spa` | `web-spa` |
| `VITE_OTEL_SAMPLING_RATIO` | Доля сэмплирования клиентских трейсов | `0.1` | `0.1` |
| `VITE_DASHBOARD_POLL_INTERVAL_MS` | Интервал Saga Polling | `1500` | `1500` |
| `SPA_HTTP_PORT` | HTTP-порт Nginx (runtime) | `8080` | `8080` |
| `OTEL_COLLECTOR_UPSTREAM` | Upstream для проксирования `/otel` | `otel-collector:4318` | `otel-collector.observability.svc:4318` |

* `SPA_HTTP_PORT` и `OTEL_COLLECTOR_UPSTREAM` подставляются в `nginx.conf` через `envsubst` на старте контейнера; переменные `VITE_*` фиксируются на этапе сборки образа.

### 9.2. Сборка и запуск
* **Сборка образа:** Multi-stage `Dockerfile` (`node:22-alpine` -> `nginx:1.27-alpine` с запуском от непривилегированного пользователя `nginx`).
* **Healthcheck:** `GET /healthz` в конфигурации Nginx возвращает `200 OK` (`text/plain`); используется в `compose` healthcheck и в Kubernetes probes.
* **Совместимость с Linkerd (Очередь 2):** порт контейнера именуется `http` (`containerPort: 8080`), в шаблон пода добавляется аннотация `config.linkerd.io/proxy-await: "enabled"`; для SSE-маршрута `/api/concierge/stream` в Nginx отключена буферизация (`proxy_buffering off`).

---

## Приложение А. Структура каталогов `services/web-spa`

```text
services/web-spa/
├── Dockerfile                  # Multi-stage: node:22-alpine (build) -> nginx:1.27-alpine (static)
├── nginx.conf                  # Раздача SPA (try_files) + проксирование /api, /auth и /otel
├── package.json                # React 19, TanStack Query, @opentelemetry/sdk-trace-web
├── index.html
└── src/
    ├── main.tsx                # Инициализация OTel Web SDK до монтирования React
    ├── App.tsx                 # Роутинг (/login, /, /concierge) и AuthGuard
    ├── telemetry/
    │   └── otel.ts             # Настройка WebTracerProvider + FetchInstrumentation + OTLP HTTP Exporter
    ├── api/
    │   ├── httpClient.ts       # Обертка над fetch (credentials: include, X-Requested-With, обработка 401)
    │   ├── types.ts            # DTO, строго соответствующие contracts/openapi/bff-openapi.yaml
    │   └── endpoints.ts        # Функции getMe, getDashboard, createBooking, cancelBooking, askConcierge
    ├── hooks/
    │   ├── useDashboard.ts     # TanStack Query с умным refetchInterval при наличии PENDING_PAYMENT броней
    │   └── useConciergeSSE.ts  # Управление жизненным циклом EventSource (/api/concierge/stream)
    ├── components/
    │   ├── Navbar.tsx          # Профиль, роль, баланс кредитов, плашка billingDegraded, Logout
    │   ├── RoomCard.tsx        # Карточка комнаты (STANDARD / VIP) и форма выбора слота
    │   ├── BookingList.tsx     # Активные брони, крупный PIN-код, кнопка отмены с проверкой окна 2ч
    │   └── AiDraftCard.tsx     # Карточка рекомендации AI с кнопкой бронирования в 1 клик
    └── pages/
        ├── LoginPage.tsx       # Экран входа (переход на /auth/login)
        ├── DashboardPage.tsx   # Основной экран (комнаты + мои бронирования)
        └── ConciergePage.tsx   # Экран AI-консьержа с живым прогрессом SSE
```
