-- Single-node warm-up. The table has one row per (shop, ticket_no).
SELECT cluster_name, data_center, rack, release_version, partitioner
FROM system.local;

CREATE KEYSPACE IF NOT EXISTS review_start
WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 1};

CREATE TABLE IF NOT EXISTS review_start.tickets_by_shop (
    shop text,
    ticket_no int,
    state text,
    PRIMARY KEY (shop, ticket_no)
);
TRUNCATE review_start.tickets_by_shop;
INSERT INTO review_start.tickets_by_shop (shop, ticket_no, state) VALUES ('east', 1, 'OPEN');
INSERT INTO review_start.tickets_by_shop (shop, ticket_no, state) VALUES ('east', 2, 'CLOSED');
INSERT INTO review_start.tickets_by_shop (shop, ticket_no, state) VALUES ('west', 1, 'OPEN');

SELECT shop, ticket_no, state, token(shop) AS partition_token
FROM review_start.tickets_by_shop WHERE shop = 'east';
SELECT shop, ticket_no, token(shop) AS partition_token
FROM review_start.tickets_by_shop WHERE shop = 'west';
SELECT replication FROM system_schema.keyspaces WHERE keyspace_name = 'review_start';
