-- This script resets five exercise tables in review_cql.
CREATE KEYSPACE IF NOT EXISTS review_cql
WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 1};
USE review_cql;

CREATE TABLE IF NOT EXISTS order_state (
    order_id text PRIMARY KEY, buyer text, state text, hold_reason text
);
CREATE TABLE IF NOT EXISTS reservations (
    slot text PRIMARY KEY, holder text
);
CREATE TABLE IF NOT EXISTS events_by_order (
    order_id text, seq int, event text, PRIMARY KEY (order_id, seq)
);
CREATE TABLE IF NOT EXISTS offers (
    sku text PRIMARY KEY, total_cents int, tags set<text>
);
CREATE TABLE IF NOT EXISTS click_counts (
    sku text PRIMARY KEY, clicks counter
);
TRUNCATE order_state;
TRUNCATE reservations;
TRUNCATE events_by_order;
TRUNCATE offers;
TRUNCATE click_counts;

-- A. UPDATE an absent key, then INSERT only one other column on that key.
UPDATE order_state SET state = 'NEW' WHERE order_id = 'upsert-1';
INSERT INTO order_state (order_id, buyer) VALUES ('upsert-1', 'u7');
SELECT order_id, buyer, state FROM order_state WHERE order_id = 'upsert-1';

-- B. Deliver an older event after a newer event. Use microseconds since Unix epoch.
INSERT INTO order_state (order_id, buyer) VALUES ('clock-1', 'u7');
UPDATE order_state USING TIMESTAMP 1700000000000200 SET state = 'PAID'
WHERE order_id = 'clock-1';
UPDATE order_state USING TIMESTAMP 1700000000000100 SET state = 'NEW'
WHERE order_id = 'clock-1';
SELECT state, WRITETIME(state) AS write_us FROM order_state WHERE order_id = 'clock-1';

-- C. A column tombstone shadows a late older write. A row delete removes the result.
DELETE state FROM order_state USING TIMESTAMP 1700000000000400 WHERE order_id = 'clock-1';
UPDATE order_state USING TIMESTAMP 1700000000000300 SET state = 'SENT'
WHERE order_id = 'clock-1';
SELECT buyer, state FROM order_state WHERE order_id = 'clock-1';
DELETE FROM order_state WHERE order_id = 'clock-1';
SELECT buyer, state FROM order_state WHERE order_id = 'clock-1';

-- D. Compete for a slot, then compare-and-set its holder.
INSERT INTO reservations (slot, holder) VALUES ('desk-7', 'alice') IF NOT EXISTS;
INSERT INTO reservations (slot, holder) VALUES ('desk-7', 'bob') IF NOT EXISTS;
UPDATE reservations SET holder = 'carol' WHERE slot = 'desk-7' IF holder = 'bob';
UPDATE reservations SET holder = 'carol' WHERE slot = 'desk-7' IF holder = 'alice';
SELECT holder FROM reservations WHERE slot = 'desk-7';

-- E. Atomically append two distinct event rows in one order partition.
BEGIN UNLOGGED BATCH
  INSERT INTO events_by_order (order_id, seq, event) VALUES ('o-7', 1, 'created');
  INSERT INTO events_by_order (order_id, seq, event) VALUES ('o-7', 2, 'paid');
APPLY BATCH;
SELECT seq, event FROM events_by_order WHERE order_id = 'o-7';

-- F. SAI can answer a numeric range predicate without specifying the partition key.
CREATE INDEX IF NOT EXISTS offers_cents_sai ON offers (total_cents) USING 'sai';
INSERT INTO offers (sku, total_cents) VALUES ('coffee', 2400);
INSERT INTO offers (sku, total_cents) VALUES ('kettle', 6800);
SELECT sku, total_cents FROM offers WHERE total_cents >= 5000;

-- G. Replay the same changes and compare the two results.
UPDATE offers SET tags = tags + {'sale'} WHERE sku = 'coffee';
UPDATE offers SET tags = tags + {'sale'} WHERE sku = 'coffee';
UPDATE click_counts SET clicks = clicks + 1 WHERE sku = 'coffee';
UPDATE click_counts SET clicks = clicks + 1 WHERE sku = 'coffee';
SELECT tags FROM offers WHERE sku = 'coffee';
SELECT clicks FROM click_counts WHERE sku = 'coffee';

-- H. Expire a single cell while its sibling remains live. See chapter 03 for the later read.
INSERT INTO order_state (order_id, buyer) VALUES ('ttl-1', 'u9');
UPDATE order_state USING TTL 20 SET hold_reason = 'pending' WHERE order_id = 'ttl-1';
SELECT buyer, hold_reason, TTL(hold_reason) AS remaining_s FROM order_state WHERE order_id = 'ttl-1';
