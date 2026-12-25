-- 00_databases.sql — роли и базы Q1 (внешний PostgreSQL 18 на хосте).
-- Запуск: make db-init (psql под суперпользователем postgres).
-- Пароли передаются psql-переменными из .env, в репозитории их нет.

\set ON_ERROR_STOP on

SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'booking_user', :'booking_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'booking_user')\gexec

SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'billing_user', :'billing_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'billing_user')\gexec

SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'booking_user', :'booking_password')\gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'billing_user', :'billing_password')\gexec

SELECT format('CREATE DATABASE %I OWNER %I', :'booking_db', :'booking_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'booking_db')\gexec

SELECT format('CREATE DATABASE %I OWNER %I', :'billing_db', :'billing_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'billing_db')\gexec
