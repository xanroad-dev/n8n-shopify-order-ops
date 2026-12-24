-- Run once in Supabase SQL Editor (can live in the same project alongside `invoices`).
-- Safe to re-run: uses IF NOT EXISTS throughout.

CREATE TABLE IF NOT EXISTS shopify_orders (
  id                     bigserial PRIMARY KEY,
  shopify_order_id       bigint NOT NULL UNIQUE,
  order_name             text NOT NULL,
  shop_domain            text NOT NULL DEFAULT '',
  customer_email         text NOT NULL DEFAULT '',
  customer_name          text NOT NULL DEFAULT '',
  customer_orders_count  integer NOT NULL DEFAULT 0,
  customer_total_spent   numeric(12, 2) NOT NULL DEFAULT 0,
  currency               char(3) NOT NULL DEFAULT 'USD',
  subtotal_price         numeric(12, 2) NOT NULL DEFAULT 0,
  total_discounts        numeric(12, 2) NOT NULL DEFAULT 0,
  total_tax              numeric(12, 2) NOT NULL DEFAULT 0,
  total_price            numeric(12, 2) NOT NULL DEFAULT 0,
  financial_status       text NOT NULL DEFAULT '',
  billing_country        text NOT NULL DEFAULT '',
  shipping_country       text NOT NULL DEFAULT '',
  shipping_method        text NOT NULL DEFAULT '',
  is_test_order          boolean NOT NULL DEFAULT false,
  risk_score             integer NOT NULL DEFAULT 0,
  lane                   text NOT NULL CHECK (lane IN ('FRAUD_HOLD', 'VIP', 'STANDARD')),
  signals                text NOT NULL DEFAULT '',
  order_created_at       timestamptz,
  raw_order              jsonb NOT NULL DEFAULT '{}'::jsonb,
  processed_at           timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS shopify_order_items (
  id          bigserial PRIMARY KEY,
  order_pk    bigint NOT NULL REFERENCES shopify_orders(id) ON DELETE CASCADE,
  sku         text NOT NULL DEFAULT '',
  title       text NOT NULL,
  quantity    integer NOT NULL DEFAULT 1,
  unit_price  numeric(12, 2) NOT NULL DEFAULT 0,
  line_total  numeric(12, 2) NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_shopify_orders_lane_created
  ON shopify_orders (lane, processed_at DESC);

CREATE INDEX IF NOT EXISTS idx_shopify_order_items_order_pk
  ON shopify_order_items (order_pk);

-- Daily summary view across lanes (Fraud Holds vs VIP vs Standard)
CREATE OR REPLACE VIEW v_shopify_daily_lanes AS
SELECT
  date_trunc('day', COALESCE(order_created_at, processed_at))::date AS order_day,
  currency,
  lane,
  COUNT(*)::int AS orders_count,
  SUM(total_price)::numeric(14, 2) AS gross_revenue
FROM shopify_orders
GROUP BY 1, 2, 3
ORDER BY 1 DESC, 2, 3;
