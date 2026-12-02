-- Safe to repeat on the single-node exercise cluster. The recovery target
-- is reset so that a successful read actually tests the current import.
CREATE KEYSPACE IF NOT EXISTS review_ops
  WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 1};

CREATE TABLE IF NOT EXISTS review_ops.payment (
    id text PRIMARY KEY,
    amount_cents int
);
CREATE TABLE IF NOT EXISTS review_ops.payment_recovered (
    id text PRIMARY KEY,
    amount_cents int
);

TRUNCATE review_ops.payment_recovered;
INSERT INTO review_ops.payment (id, amount_cents) VALUES ('P-7', 4200);
