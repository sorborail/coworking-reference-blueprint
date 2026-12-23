#!/usr/bin/env zsh
set -euo pipefail

echo "🚀 Инициализация структуры репозитория Coworking Reference Blueprint..."

# 1. Документация, ADR, шаблоны и спецификации
mkdir -p docs/{adr,specs,templates,diagrams}

# 2. Единые контракты API-First / Event-First
mkdir -p contracts/{openapi,asyncapi}

# 3. Микросервисы и фронтенд (Polyglot Stack)
# Go BFF / API Gateway (DS-01)
mkdir -p services/bff-gateway/{cmd/bff,internal/{auth,proxy,composer,sse,ratelimit,telemetry,config}}

# Java 25 + Quarkus Native Booking Service (DS-02)
mkdir -p services/booking-service/src/{main/{java/com/coworking/booking/{domain/{model,event,repository},application,adapters/{in/{rest,nats},out/{postgres,outbox}},config},resources/db/migration},test/java/com/coworking/booking}

# Go Hexagonal Billing Service (DS-03)
mkdir -p services/billing-service/{cmd/billing,internal/{domain,app,adapters/{in/{http,nats},out/postgres},telemetry},migrations}

# Rust SmartLock ACL Adapter (DS-04)
mkdir -p services/smartlock-acl/src/{domain,adapters/{nats,vendor_http},telemetry}

# Rust AI Concierge ACL Adapter (DS-05)
mkdir -p services/ai-concierge-acl/src/{domain,adapters/{nats,llm_http},guard,telemetry}

# Вспомогательный мок внешнего API умных замков (для стенда)
mkdir -p services/smartlock-mock

# React SPA (Thin Client без JWT + OTel Web SDK)
mkdir -p services/web-spa/src/{api,components,pages,telemetry}

# 4. Аналитический контур Data Mesh (DS-06)
mkdir -p data-platform/{nifi/templates,dbt/{models/{staging,silver,gold},tests},airflow/dags,duckdb}

# 5. Инфраструктура и профили развертывания
mkdir -p deploy/compose/{keycloak,nats,postgres,otel,grafana/provisioning/{datasources,dashboards}}
mkdir -p deploy/k8s/{base/{namespaces,secrets,valkey-sentinel,postgres,nats,keycloak,services,observability},overlays/{minikube-ha,linkerd-mesh}}

# 6. GitHub Actions CI/CD и скрипты
mkdir -p .github/workflows scripts

# Создание базовых служебных файлов (если отсутствуют)
[[ -f .gitignore ]] || cat << 'EOF' > .gitignore
# OS & IDE
.DS_Store
.idea/
.vscode/
*.iml

# Secrets & Env
.env
.env.local
*.pem
*.key

# Go
bin/
coverage.out

# Java / Maven / GraalVM
target/
!.mvn/wrapper/maven-wrapper.jar

# Rust
target/

# Node / React
node_modules/
dist/

# Data Mesh local artifacts
data-platform/duckdb/*.duckdb*
data-platform/dbt/target/
data-platform/dbt/dbt_packages/
EOF

# Создание плейсхолдеров для еще не заполненных документов Очереди 0
touch docs/adr/{ADR-001-token-handler-bff.md,ADR-002-polyglot-stack.md,ADR-003-nats-jetstream-backbone.md,ADR-004-uuidv7-strategy.md,ADR-005-two-vector-observability.md}
touch docs/specs/DS-06-data-mesh-analytics.md
touch contracts/openapi/{bff-openapi.yaml,booking-openapi.yaml,billing-openapi.yaml}
touch contracts/asyncapi/nats-events.yaml
touch .github/workflows/{ci-contracts.yml,build-push-ghcr.yml}

echo "✅ Структура каталогов успешно создана!"