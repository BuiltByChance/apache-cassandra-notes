-- This script resets only its two review_model exercise tables.
CREATE KEYSPACE IF NOT EXISTS review_model
WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 1};
USE review_model;

CREATE TABLE IF NOT EXISTS orders_by_id (
    order_id text PRIMARY KEY,
    buyer text,
    placed_at timestamp,
    state text,
    total_cents int
);
CREATE TABLE IF NOT EXISTS orders_by_buyer_day (
    buyer text,
    utc_day date,
    placed_at timestamp,
    order_id text,
    state text,
    total_cents int,
    PRIMARY KEY ((buyer, utc_day), placed_at, order_id)
) WITH CLUSTERING ORDER BY (placed_at DESC, order_id ASC);
TRUNCATE orders_by_id;
TRUNCATE orders_by_buyer_day;

INSERT INTO orders_by_id (order_id, buyer, placed_at, state, total_cents)
VALUES ('o-100', 'u7', '2026-06-01T23:58:00Z', 'NEW', 2400);
INSERT INTO orders_by_id (order_id, buyer, placed_at, state, total_cents)
VALUES ('o-101', 'u7', '2026-06-02T00:01:00Z', 'NEW', 3200);
INSERT INTO orders_by_id (order_id, buyer, placed_at, state, total_cents)
VALUES ('o-102', 'u7', '2026-06-02T00:01:00Z', 'NEW', 4500);
INSERT INTO orders_by_id (order_id, buyer, placed_at, state, total_cents)
VALUES ('o-103', 'u7', '2026-06-02T00:04:00Z', 'NEW', 8000);
INSERT INTO orders_by_id (order_id, buyer, placed_at, state, total_cents)
VALUES ('o-104', 'u8', '2026-06-02T00:05:00Z', 'NEW', 7700);

INSERT INTO orders_by_buyer_day (buyer, utc_day, placed_at, order_id, state, total_cents)
VALUES ('u7', '2026-06-01', '2026-06-01T23:58:00Z', 'o-100', 'NEW', 2400);
INSERT INTO orders_by_buyer_day (buyer, utc_day, placed_at, order_id, state, total_cents)
VALUES ('u7', '2026-06-02', '2026-06-02T00:01:00Z', 'o-101', 'NEW', 3200);
INSERT INTO orders_by_buyer_day (buyer, utc_day, placed_at, order_id, state, total_cents)
VALUES ('u7', '2026-06-02', '2026-06-02T00:01:00Z', 'o-102', 'NEW', 4500);
INSERT INTO orders_by_buyer_day (buyer, utc_day, placed_at, order_id, state, total_cents)
VALUES ('u7', '2026-06-02', '2026-06-02T00:04:00Z', 'o-103', 'NEW', 8000);
INSERT INTO orders_by_buyer_day (buyer, utc_day, placed_at, order_id, state, total_cents)
VALUES ('u8', '2026-06-02', '2026-06-02T00:05:00Z', 'o-104', 'NEW', 7700);

-- A. Point lookup, then latest two within a single partition.
SELECT buyer, total_cents FROM orders_by_id WHERE order_id = 'o-103';
SELECT order_id, placed_at FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02' LIMIT 2;

-- B. Time slice within a partition. Equal timestamps retain both order IDs.
SELECT order_id FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at >= '2026-06-02T00:00:00Z' AND placed_at < '2026-06-02T00:04:00Z';

-- C. Split a window crossing UTC midnight into its two bucket reads, newest first.
SELECT order_id FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at >= '2026-06-02T00:00:00Z' AND placed_at < '2026-06-02T00:04:00Z';
SELECT order_id FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-01'
  AND placed_at >= '2026-06-01T23:55:00Z' AND placed_at < '2026-06-02T00:00:00Z';
SELECT count(*) FROM orders_by_buyer_day WHERE buyer = 'u7' AND utc_day = '2026-06-02';

-- D. Observe a stale query table and reconcile it using the full row key.
UPDATE orders_by_id SET state = 'PAID' WHERE order_id = 'o-103';
SELECT state FROM orders_by_id WHERE order_id = 'o-103';
SELECT state FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at = '2026-06-02T00:04:00Z' AND order_id = 'o-103';
UPDATE orders_by_buyer_day SET state = 'PAID'
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at = '2026-06-02T00:04:00Z' AND order_id = 'o-103';
SELECT state FROM orders_by_buyer_day
WHERE buyer = 'u7' AND utc_day = '2026-06-02'
  AND placed_at = '2026-06-02T00:04:00Z' AND order_id = 'o-103';
