"""Run the order-list and replay exercises against the local Cassandra lab."""

import os
from time import time_ns
from uuid import uuid4

from cassandra import ConsistencyLevel, Unavailable
from cassandra.cluster import EXEC_PROFILE_DEFAULT, Cluster, ExecutionProfile
from cassandra.policies import (
    DCAwareRoundRobinPolicy,
    FallthroughRetryPolicy,
    TokenAwarePolicy,
)


def create_schema(session):
    session.execute("""
        CREATE KEYSPACE IF NOT EXISTS review_driver
        WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 1}
    """, timeout=60)
    session.execute("""
        CREATE TABLE IF NOT EXISTS review_driver.orders_by_buyer (
            buyer_id uuid, order_no int, note text,
            PRIMARY KEY (buyer_id, order_no)
        ) WITH CLUSTERING ORDER BY (order_no DESC)
    """, timeout=60)
    session.execute("""
        CREATE TABLE IF NOT EXISTS review_driver.order_counts (
            buyer_id uuid PRIMARY KEY, orders counter
        )
    """, timeout=60)


def write_orders(session, buyer_id):
    insert = session.prepare("""
        INSERT INTO review_driver.orders_by_buyer (buyer_id, order_no, note)
        VALUES (?, ?, ?) USING TIMESTAMP ?
    """)
    version_us = time_ns() // 1_000
    for order_no in range(1, 5):
        command = insert.bind((buyer_id, order_no, "O'Connor", version_us))
        session.execute(command)

    last_order = insert.bind((buyer_id, 5, "O'Connor", version_us))
    session.execute(last_order)
    # Replay the fifth order as if the application had missed its acknowledgement.
    session.execute(last_order)
    return version_us


def read_pages(session, buyer_id, version_us):
    select = session.prepare("""
        SELECT order_no, note, writetime(note) AS version_us
        FROM review_driver.orders_by_buyer WHERE buyer_id = ?
    """)
    request = select.bind((buyer_id,))
    request.fetch_size = 2
    cursor = None
    observed = []
    while True:
        result = session.execute(request, paging_state=cursor)
        numbers = [row.order_no for row in result.current_rows]
        assert len(numbers) <= request.fetch_size, numbers
        for row in result.current_rows:
            assert row.note == "O'Connor" and row.version_us == version_us, row
        print(f"page {numbers}")
        observed.extend(numbers)
        cursor = result.paging_state
        if cursor is None:
            break
    assert observed == [5, 4, 3, 2, 1], observed
    print("upsert replay: 5 orders, original values and timestamps")

    # Fewer replicas exist than this read requires. Exercise a real driver error.
    request.consistency_level = ConsistencyLevel.TWO
    try:
        session.execute(request)
    except Unavailable as error:
        assert (error.required_replicas, error.alive_replicas) == (2, 1), error
        print("unavailable: required=2 alive=1")
    else:
        raise AssertionError("expected Unavailable for RF=1 and CL=TWO")


def replay_increment(session, buyer_id):
    increment = session.prepare("""
        UPDATE review_driver.order_counts SET orders = orders + 1
        WHERE buyer_id = ?
    """).bind((buyer_id,))
    session.execute(increment)
    session.execute(increment)
    read_count = session.prepare("""
        SELECT orders FROM review_driver.order_counts WHERE buyer_id = ?
    """)
    total = session.execute(read_count, (buyer_id,)).one().orders
    assert total == 2, total
    print(f"counter replay: {total}")


def main():
    host = os.getenv("CASSANDRA_HOST", "127.0.0.1")
    port = int(os.getenv("CASSANDRA_PORT", "9042"))
    profile = ExecutionProfile(
        load_balancing_policy=TokenAwarePolicy(DCAwareRoundRobinPolicy(local_dc="dc1")),
        consistency_level=ConsistencyLevel.LOCAL_ONE,
        retry_policy=FallthroughRetryPolicy(),
        request_timeout=10.0,
    )
    with Cluster([host], port=port, protocol_version=4,
                 execution_profiles={EXEC_PROFILE_DEFAULT: profile}) as cluster:
        session = cluster.connect()
        dc = session.execute("SELECT data_center FROM system.local").one().data_center
        assert dc == "dc1", dc
        create_schema(session)
        buyer_id = uuid4()  # Isolate this run, including its counter, from earlier runs.
        version_us = write_orders(session, buyer_id)
        read_pages(session, buyer_id, version_us)
        replay_increment(session, buyer_id)
    assert session.is_shutdown and cluster.is_shutdown
    print("PASS: session and cluster closed")


if __name__ == "__main__":
    main()
