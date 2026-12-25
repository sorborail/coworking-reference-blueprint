-- 20_booking_seed.sql — канонический каталог комнат (DS-02 §2.3).
-- Запуск: make seed (psql -d booking_db). ID нельзя менять: на них ссылаются BDD/E2E.

\set ON_ERROR_STOP on

INSERT INTO rooms (id, name, tier, capacity, price_per_half_hour) VALUES
  ('01940000-0000-7000-8000-000000000010', 'Alpha', 'STANDARD', 6, 50.00),
  ('01940000-0000-7000-8000-000000000011', 'Beta', 'STANDARD', 4, 40.00),
  ('01940000-0000-7000-8000-000000000012', 'Focus', 'STANDARD', 2, 30.00),
  ('01940000-0000-7000-8000-000000000020', 'Boardroom', 'VIP', 12, 90.00),
  ('01940000-0000-7000-8000-000000000021', 'Summit', 'VIP', 8, 70.00)
ON CONFLICT (id) DO UPDATE
  SET name = EXCLUDED.name,
      tier = EXCLUDED.tier,
      capacity = EXCLUDED.capacity,
      price_per_half_hour = EXCLUDED.price_per_half_hour;
