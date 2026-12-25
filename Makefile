SHELL := /bin/bash

-include .env
export

COMPOSE := docker compose -f deploy/compose/docker-compose.yml --env-file .env
PG_LOCAL := psql -h $(or $(PGHOST_LOCAL),127.0.0.1) -p $(or $(PG_PORT),5432) -U $(or $(PG_SUPERUSER),postgres)
BOOKING_DB := $(or $(BOOKING_DB),booking_db)
BILLING_DB := $(or $(BILLING_DB),billing_db)
PSQL_BOOKING := psql -h $(or $(PGHOST_LOCAL),127.0.0.1) -p $(or $(PG_PORT),5432) -U $(or $(BOOKING_DB_USER),booking) -d $(BOOKING_DB)
PSQL_BILLING := psql -h $(or $(PGHOST_LOCAL),127.0.0.1) -p $(or $(PG_PORT),5432) -U $(or $(BILLING_DB_USER),billing) -d $(BILLING_DB)

.PHONY: help env up down ps logs db-init db-reset seed pg-check probe-otel check q0

help:
	@echo "make env       - создать .env из .env.example"
	@echo "make up        - поднять стенд (Valkey, NATS, Keycloak, OTel, Grafana)"
	@echo "make down      - остановить стенд"
	@echo "make ps/logs   - статус и логи"
	@echo "make db-init   - роли, базы, схемы и seed во внешнем PostgreSQL"
	@echo "make db-reset  - удалить и пересоздать booking_db/billing_db"
	@echo "make seed      - только seed-данные"
	@echo "make pg-check  - проверка подключения из контейнера"
	@echo "make check     - compose config + гейт трассировки Q0"

env:
	@test -f .env || (cp .env.example .env && echo 'создан .env — поменяйте пароли')

up: env
	$(COMPOSE) up -d
	$(COMPOSE) ps

down:
	$(COMPOSE) down

ps:
	$(COMPOSE) ps

logs:
	$(COMPOSE) logs -f --tail=100

db-init: env
	@test -n "$(BOOKING_DB_USER)" || { echo 'Переменные .env не загружены (файл создан только что) — повторите make db-init'; exit 1; }
	$(PG_LOCAL) -d postgres \
		-v booking_user=$(BOOKING_DB_USER) -v booking_password=$(BOOKING_DB_PASSWORD) \
		-v billing_user=$(BILLING_DB_USER) -v billing_password=$(BILLING_DB_PASSWORD) \
		-v booking_db=$(BOOKING_DB) -v billing_db=$(BILLING_DB) \
		-f scripts/db/00_databases.sql
	$(PSQL_BOOKING) -f scripts/db/10_booking_schema.sql
	$(PSQL_BILLING) -f scripts/db/11_billing_schema.sql
	$(PSQL_BOOKING) -f scripts/db/20_booking_seed.sql
	$(PSQL_BILLING) -f scripts/db/21_billing_seed.sql

db-reset: env
	$(PG_LOCAL) -d postgres -c "DROP DATABASE IF EXISTS $(BOOKING_DB) WITH (FORCE)"
	$(PG_LOCAL) -d postgres -c "DROP DATABASE IF EXISTS $(BILLING_DB) WITH (FORCE)"
	$(MAKE) --no-print-directory db-init

seed: env
	$(PSQL_BOOKING) -f scripts/db/20_booking_seed.sql
	$(PSQL_BILLING) -f scripts/db/21_billing_seed.sql

pg-check: env
	docker run --rm -e PGPASSWORD=$(BOOKING_DB_PASSWORD) postgres:18-alpine \
		psql "host=$(PG_HOST) port=$(PG_PORT) user=$(BOOKING_DB_USER) dbname=$(BOOKING_DB)" \
		-tAc "select 'ok: ' || current_user || '@' || current_database() || ', rooms=' || count(*) from rooms"

probe-otel:
	@curl -sf http://127.0.0.1:$(or $(OTEL_HEALTH_PORT),13133)/ >/dev/null && echo 'otel collector: ready'

check: env
	$(COMPOSE) config -q && echo 'compose config: ok'
	node scripts/check-q0.mjs

q0:
	node scripts/check-q0.mjs
