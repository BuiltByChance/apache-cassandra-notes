-- Resets just this exercise's table before the first observation.
CREATE KEYSPACE IF NOT EXISTS review_storage
  WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 1}
  AND durable_writes = true;

CREATE TABLE IF NOT EXISTS review_storage.order_state (
    id text PRIMARY KEY,
    state text,
    amount_cents int
) WITH compaction = {'class': 'SizeTieredCompactionStrategy', 'min_threshold': '4'}
  AND gc_grace_seconds = 864000;

TRUNCATE review_storage.order_state;
INSERT INTO review_storage.order_state (id, state, amount_cents)
VALUES ('O-101', 'NEW', 7900);
