-- 11_billing_schema.sql — схема billing_db (DS-03 §4).
-- Запуск: make db-init (psql -d billing_db).

\set ON_ERROR_STOP on

CREATE TABLE IF NOT EXISTS tariffs (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  name VARCHAR(32) NOT NULL UNIQUE CHECK (name IN ('Monthly', 'Annual')),
  term_days INTEGER NOT NULL CHECK (term_days > 0),
  min_deposit NUMERIC(12,2) NOT NULL CHECK (min_deposit >= 0),
  deposit_discount NUMERIC(4,2) NOT NULL DEFAULT 0 CHECK (deposit_discount >= 0 AND deposit_discount < 1)
);

CREATE TABLE IF NOT EXISTS wallets (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  user_id VARCHAR(64) NOT NULL UNIQUE,
  available_balance NUMERIC(12,2) NOT NULL CHECK (available_balance >= 0),
  reserved_balance NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (reserved_balance >= 0),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  version BIGINT NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS deposits (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  user_id VARCHAR(64) NOT NULL,
  tariff_id UUID NOT NULL REFERENCES tariffs(id),
  principal NUMERIC(12,2) NOT NULL CHECK (principal >= 0),
  remaining NUMERIC(12,2) NOT NULL CHECK (remaining >= 0),
  starts_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  valid_until TIMESTAMPTZ NOT NULL,
  status VARCHAR(16) NOT NULL CHECK (status IN ('ACTIVE', 'EXPIRED'))
);

-- Один активный депозит на клиента.
CREATE UNIQUE INDEX IF NOT EXISTS deposits_one_active_idx ON deposits (user_id) WHERE status = 'ACTIVE';

CREATE TABLE IF NOT EXISTS ledger_entries (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  wallet_id UUID NOT NULL REFERENCES wallets(id),
  booking_id UUID,
  case_id UUID,
  source_event_id UUID NOT NULL,
  operation_type VARCHAR(32) NOT NULL CHECK (operation_type IN ('DEPOSIT_ACTIVATION', 'RESERVE', 'CAPTURE', 'REFUND', 'PENALTY_RETAINED', 'COMPENSATION')),
  amount NUMERIC(12,2) NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS ledger_idempotency_idx ON ledger_entries (booking_id, operation_type) WHERE booking_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS outbox_events (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  aggregate_id UUID NOT NULL,
  subject VARCHAR(128) NOT NULL,
  payload JSONB NOT NULL,
  headers JSONB NOT NULL,
  status VARCHAR(16) NOT NULL CHECK (status IN ('NEW', 'PUBLISHED')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS processed_events (
  event_id UUID PRIMARY KEY,
  consumer_name VARCHAR(64) NOT NULL,
  processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS support_cases (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  user_id VARCHAR(64) NOT NULL,
  booking_id UUID,
  category VARCHAR(32) NOT NULL CHECK (category IN ('BILLING_DISPUTE', 'ACCESS_ISSUE', 'OTHER')),
  reason TEXT NOT NULL,
  status VARCHAR(16) NOT NULL CHECK (status IN ('OPEN', 'IN_REVIEW', 'RESOLVED', 'REJECTED')),
  resolution_action VARCHAR(16) CHECK (resolution_action IN ('REFUND', 'REJECT')),
  resolution_amount NUMERIC(12,2),
  resolution_comment TEXT,
  resolved_by VARCHAR(64),
  resolved_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS support_case_attachments (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  case_id UUID NOT NULL REFERENCES support_cases(id),
  file_name TEXT NOT NULL,
  content_type TEXT NOT NULL CHECK (content_type IN ('image/png', 'image/jpeg', 'application/pdf', 'text/plain')),
  size_bytes INTEGER NOT NULL CHECK (size_bytes > 0 AND size_bytes <= 5242880),
  storage_path TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
