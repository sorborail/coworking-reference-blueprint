-- 21_billing_seed.sql — тарифы (company model: Monthly / Annual).
-- Запуск: make seed (psql -d billing_db).

\set ON_ERROR_STOP on

INSERT INTO tariffs (id, name, term_days, min_deposit, deposit_discount) VALUES
  ('01940000-0000-7000-8000-000000000101', 'Monthly', 30, 5000.00, 0.00),
  ('01940000-0000-7000-8000-000000000102', 'Annual', 365, 50000.00, 0.10)
ON CONFLICT (name) DO UPDATE
  SET term_days = EXCLUDED.term_days,
      min_deposit = EXCLUDED.min_deposit,
      deposit_discount = EXCLUDED.deposit_discount;
