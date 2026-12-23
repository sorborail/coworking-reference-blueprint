# DS-07: Web SPA (Thin Client & Browser Telemetry)

## 1. Паспорт и бизнес-контекст
* **ID документа:** `DS-07`
* **Версия / Статус:** `1.0` | `Approved`
* **Владелец (Bounded Context):** `Client Presentation Perimeter` (Frontend / Thin Client)
* **Технологический стек:** React 19, TypeScript 5, Vite, Tailwind CSS, TanStack Query (server-state & polling), OpenTelemetry Web SDK (`@opentelemetry/sdk-trace-web`, `@opentelemetry/instrumentation-fetch`, `W3CTraceContextPropagator`), Nginx (раздача статики и reverse-proxy на `/api`, `/auth` и `/otel`).
* **Контракты (Принцип API-First):**
  * Потребляемый контракт: [`contracts/openapi/bff-openapi.yaml`](../../contracts/openapi/bff-openapi.yaml)
  * *Назначение в процессе:* Контракт BFF разрабатывается до реализации фронтенда и проверяется в CI на отсутствие расхождений (Spec-to-Code Drift Check).
* **Связанные ADR:** `ADR-001` (Token Handler BFF Pattern), `ADR-005` (Two-Vector Observability).

### 1.1. Jobs To Be Done (JTBD) — Ценность и потребность
* **Core Job (Сотрудник / Менеджер коворкинга):**
  > **Когда** мне нужно забронировать переговорную комнату, узнать PIN-код от двери или попросить AI подобрать слот, **я хочу** видеть актуальное расписание, свой баланс кредитов и статусы асинхронных операций в понятном веб-интерфейсе без ручной перезагрузки страницы, **чтобы** управлять бронями за пару кликов.
* **Security & Observability Job (Инженер ИБ / SRE):**
  > **Когда** пользователь работает в браузере, **я хочу**, чтобы фронтенд не хранил токены доступа в JS-памяти/Storage и при этом генерировал W3C `traceparent` при каждом пользовательском действии, **чтобы** исключить кражу сессии при XSS и видеть реальную задержку глазами пользователя (Browser-to-Backend Tracing) в Grafana.

### 1.2. Границы ответственности
* **In Scope (Делает приложение):**
  * Отрисовка 3 экранов: `/login` (вход через SSO), `/` (дашборд комнат, броней и баланса) и `/concierge` (AI-подбор по SSE).
  * Управление серверным состоянием (кэширование, фоновый поллинг статуса саги бронирования до получения PIN-кода).
  * Поддержка активного соединения `EventSource` (`GET /api/concierge/stream`) для отображения прогресса работы AI-консьержа.
  * Генерация клиентских спанов OpenTelemetry и инъекция `traceparent` в исходящие запросы к BFF.
* **Out of Scope (Делегировано соседним контекстам):**
  * Хранение и обновление OAuth2 токенов, OIDC PKCE-обмен и ротация сессий (делегировано `DS-01: Go BFF`).
  * Валидация бизнес-правил бронирования и расчет штрафов (делегировано `DS-02: Booking Service` — фронтенд лишь показывает UX-подсказку).

### 1.3. Архитектура модулей SPA (Layered Frontend)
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

## 2. Бизнес-логика и UX-правила клиента

### 2.1. Глоссарий (Ubiquitous Language)

| Термин | Определение в контексте SPA |
| :--- | :--- |
| **Thin Security Client** | Модель фронтенда без OIDC SDK и JWT: аутентификация определяется исключительно наличием активной `HttpOnly` сессии на BFF (`GET /api/me`). |
| **Saga Polling** | Автоматический опрос `GET /api/dashboard` (раз в 1.5 сек), пока у созданной брони статус `PENDING_PAYMENT` или `CONFIRMED`, до перехода в финальный `ACCESS_READY` (появление PIN-кода) или `CANCELLED`. |
| **Degraded Banner** | Информационное уведомление в шапке дашборда при получении флага `billingDegraded: true` от BFF (`BR-EDGE-04`). |

### 2.2. Бизнес-правила представления (UI/UX Rules)
* **`BR-SPA-01` (Отсутствие токенов в браузере):** В коде приложения запрещено обращение к `localStorage` и `sessionStorage` для хранения данных авторизации. При получении `HTTP 401` от любого эндпоинта `/api/*` клиент сбрасывает кэш TanStack Query и переводит роутер на `/login`.
* **`BR-SPA-02` (CSRF-заголовок на мутациях):** Единый HTTP-клиент (`src/api/httpClient.ts`) автоматически добавляет `credentials: 'include'` ко всем запросам и заголовок `X-Requested-With: XMLHttpRequest` ко всем методам, отличным от `GET`/`HEAD` (синхронизировано с `BR-EDGE-02`).
* **`BR-SPA-03` (Информирование о ролях и штрафах):**
  * Для пользователя с ролью `employee` комнаты категории `VIP` отображаются в списке с бейджем `Только для Manager` и заблокированной кнопкой бронирования.
  * При нажатии «Отменить бронь», если до начала слота осталось менее 120 минут, модальное окно явно предупреждает об удержании штрафа 50% кредитов (`BR-05`).
* **`BR-SPA-04` (Отображение прогресса AI через SSE):** На странице `/concierge` после отправки запроса `POST /api/concierge/recommend` интерфейс отображает пошаговый индикатор на основе событий из `EventSource` (`analyzing` -> `recommendation_ready` или переход к ручному фильтру при `fallback`).

### 2.3. Сценарии использования в формате BDD (Use Cases)

```gherkin
Feature: Пользовательский интерфейс бронирования и AI-консьержа

  Scenario: UC-SPA-01 Редирект неавторизованного пользователя на вход через BFF (BR-SPA-01)
    Given пользователь открывает приложение без активной cookie "coworking_sid"
    When SPA при загрузке вызывает "GET /api/me" и получает HTTP 401
    Then SPA отображает страницу "/login" с кнопкой входа
    When пользователь нажимает "Войти через Keycloak"
    Then браузер выполняет переход на "/auth/login" (полноценный навигационный редирект без XHR/fetch)

  Scenario: UC-SPA-02 Создание брони и ожидание PIN-кода в реальном времени
    Given пользователь авторизован на странице "/" (Dashboard)
    When пользователь выбирает комнату "Alpha", слот "10:00 - 11:00" и нажимает "Забронировать"
    Then SPA отправляет "POST /api/bookings" с заголовками "X-Requested-With" и "traceparent"
    And после получения HTTP 202 показывает карточку брони со статусом "Ожидает оплаты..."
    And автоматически обновляет список до появления статуса "Готово к доступу" и отображения 6-значного PIN-кода

  Scenario: UC-SPA-03 Подбор комнаты через AI-консьержа по SSE (BR-SPA-04)
    Given пользователь находится на странице "/concierge" и открыто SSE-соединение "/api/concierge/stream"
    When пользователь вводит "Тихая комната завтра на час для 4 человек" и нажимает "Подобрать"
    Then SPA отображает индикатор прогресса по мере получения SSE-событий от BFF
    And после события "recommendation_ready" показывает карточку черновика с кнопкой "Подтвердить бронь в 1 клик"
```

---

## 3. Структура каталогов `services/web-spa`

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

---

## 4. Внешние интерфейсы и контракты
* **Синхронные запросы:** Все вызовы идут на относительный путь `/api/...` и `/auth/...` того же origin, с которого загружено SPA (устраняет проблемы с `SameSite=Strict` cookie и preflight CORS).
* **Асинхронный поток:** `EventSource('/api/concierge/stream', { withCredentials: true })` с обработкой именованных событий `status` (`analyzing`, `recommendation_ready`, `fallback`).

---

## 5. Модель хранения и управление данными
* **Персистентное хранилище в браузере:** Отсутствует (`localStorage` / `IndexedDB` не используются).
* **In-Memory Cache:** Управляется библиотекой **TanStack Query** (`staleTime: 10s`), автоматически инвалидируется при мутациях (`createBooking`, `cancelBooking`) и полностью очищается при `logout`.

---

## 6. Безопасность и управление доступом
* **Strict CSP (Content Security Policy):** В `nginx.conf` задаются заголовки `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff` и строгий `Content-Security-Policy` (`default-src 'self'`), минимизирующий вектор XSS.
* **Same-Origin Routing:** За счет проксирования `/api` и `/auth` через Nginx контейнера SPA (в `compose`) или NGINX Ingress (в `Minikube`) браузер работает в едином домене, что позволяет использовать максимально строгую политику `SameSite=Strict` для куки `coworking_sid`.

---

## 7. Наблюдаемость — Observability (Browser-to-Backend OTel)
* **Экспорт телеметрии из браузера:** `@opentelemetry/exporter-trace-otlp-http` отправляет клиентские спаны на `/otel/v1/traces` (проксируется Nginx на `otel-collector:4318`), где настроены CORS-заголовки OTel Collector.
* **Атрибуты клиентских спанов:** `service.name="web-spa"`, `user_agent.original`, `http.request.method`, `url.full`, `http.response.status_code`.
* **Ценность для демонстрации:** В Grafana Tempo / Jaeger каждый бизнес-сценарий начинается с корневого спана `web-spa` (показывающего реальное время ожидания пользователем в браузере) и разворачивается в дерево вызовов `bff-gateway -> booking-service -> NATS -> billing-service / smartlock-acl`.

---

## 8. Стратегия тестирования и критерии приемки
* **Component & Unit тесты (Vitest + React Testing Library):**
  * Проверка блокировки VIP-комнат для роли `employee` (`BR-SPA-03`), отображения предупреждения о 50% штрафе при отмене < 2 часов и обработки деградации биллинга (`billingDegraded: true`).
* **E2E Smoke-тест (Playwright):**
  * Сквозной сценарий: логин через Keycloak -> проверка отсутствия JWT в `localStorage`/`sessionStorage` -> бронирование комнаты -> получение PIN-кода -> отмена брони.

---

## 9. Эксплуатация и развертывание
* **Сборка образа:** Multi-stage `Dockerfile` (`node:22-alpine` -> `nginx:1.27-alpine` с запуском от непривилегированного пользователя `nginx`).
* **Переменные сборки (`Vite`):** `VITE_OTEL_EXPORTER_URL=/otel/v1/traces`, `VITE_SERVICE_NAME=web-spa`.
* **Healthcheck:** `GET /healthz` в конфигурации Nginx возвращает `200 OK` (`plain/text`).
