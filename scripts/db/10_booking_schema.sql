-- 10_booking_schema.sql — схема booking_db (DS-02 §4).
-- Запуск: make db-init (psql -d booking_db).

\set ON_ERROR_STOP on

-- Нужно для EXCLUDE USING gist (room_id WITH =, tstzrange(...) WITH &&).
CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TABLE IF NOT EXISTS rooms (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  name VARCHAR(100) NOT NULL UNIQUE,
  tier VARCHAR(20) NOT NULL CHECK (tier IN ('STANDARD', 'VIP')),
  capacity INTEGER NOT NULL CHECK (capacity > 0),
  price_per_half_hour NUMERIC(10,2) NOT NULL CHECK (price_per_half_hour >= 0)
);

CREATE TABLE IF NOT EXISTS bookings (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  user_id VARCHAR(64) NOT NULL,
  room_id UUID NOT NULL REFERENCES rooms(id),
  room_tier VARCHAR(20) NOT NULL CHECK (room_tier IN ('STANDARD', 'VIP')),
  slot_start TIMESTAMPTZ NOT NULL,
  slot_end TIMESTAMPTZ NOT NULL,
  total_price NUMERIC(10,2) NOT NULL CHECK (total_price >= 0),
  status VARCHAR(32) NOT NULL CHECK (status IN ('PENDING_PAYMENT', 'CONFIRMED', 'ACCESS_READY', 'CANCELLED')),
  access_pin VARCHAR(16),
  cancellation_reason VARCHAR(64),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  version BIGINT NOT NULL DEFAULT 0,
  CONSTRAINT bookings_slot_order CHECK (slot_end > slot_start)
);

-- BR-03: пересечение активных броней одной комнаты запрещено на уровне БД.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'bookings_no_overlap') THEN
    ALTER TABLE bookings ADD CONSTRAINT bookings_no_overlap
      EXCLUDE USING gist (room_id WITH =, tstzrange(slot_start, slot_end) WITH &&)
      WHERE (status IN ('PENDING_PAYMENT', 'CONFIRMED', 'ACCESS_READY'));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS bookings_user_idx ON bookings (user_id, slot_start DESC);

CREATE TABLE IF NOT EXISTS outbox_events (
  id UUID PRIMARY KEY DEFAULT uuidv7(),
  aggregate_id UUID NOT NULL,
  subject VARCHAR(128) NOT NULL,
  payload JSONB NOT NULL,
  headers JSONB NOT NULL,
  status VARCHAR(16) NOT NULL CHECK (status IN ('NEW', 'PUBLISHED')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS outbox_events_new_idx ON outbox_events (created_at) WHERE status = 'NEW';

CREATE TABLE IF NOT EXISTS processed_events (
  event_id UUID PRIMARY KEY,
  consumer_name VARCHAR(64) NOT NULL,
  processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- BR-07: проекция прав клиента из tariff-событий billing.
CREATE TABLE IF NOT EXISTS client_entitlement (
  user_id VARCHAR(64) PRIMARY KEY,
  vip_access BOOLEAN NOT NULL DEFAULT false,
  ai_requests_per_minute INTEGER NOT NULL DEFAULT 5,
  valid_until TIMESTAMPTZ NOT NULL,
  source_event_id UUID NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
