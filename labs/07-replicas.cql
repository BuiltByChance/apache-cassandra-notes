-- Run only after all three nodes in the cluster profile are Up/Normal.
CREATE KEYSPACE IF NOT EXISTS review_ring
WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 3};

CREATE TABLE IF NOT EXISTS review_ring.receipts (
    receipt_id text PRIMARY KEY,
    state text
);
CONSISTENCY ALL;
INSERT INTO review_ring.receipts (receipt_id, state) VALUES ('r-7', 'OPEN');
SELECT receipt_id, state, token(receipt_id) AS partition_token
FROM review_ring.receipts WHERE receipt_id = 'r-7';
SELECT peer, data_center, rack FROM system.peers_v2;
