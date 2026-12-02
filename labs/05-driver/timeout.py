"""Demonstrate a real client deadline against the single-node Compose lab."""

import subprocess
from pathlib import Path

from cassandra import OperationTimedOut
from cassandra.cluster import EXEC_PROFILE_DEFAULT, Cluster, ExecutionProfile
from cassandra.policies import DCAwareRoundRobinPolicy, FallthroughRetryPolicy


ROOT = Path(__file__).resolve().parents[2]
QUERY = "SELECT data_center FROM system.local"


def main():
    profile = ExecutionProfile(
        load_balancing_policy=DCAwareRoundRobinPolicy(local_dc="dc1"),
        retry_policy=FallthroughRetryPolicy(),
    )
    with Cluster(["127.0.0.1"], protocol_version=4, idle_heartbeat_interval=0,
                 execution_profiles={EXEC_PROFILE_DEFAULT: profile}) as cluster:
        session = cluster.connect()
        assert session.execute(QUERY).one().data_center == "dc1"
        subprocess.run(["docker", "compose", "pause", "node1"], cwd=ROOT, check=True)
        try:
            session.execute(QUERY, timeout=1.0)
        except OperationTimedOut:
            print("client deadline: OperationTimedOut")
        else:
            raise AssertionError("expected a client timeout while node1 was paused")
        finally:
            subprocess.run(["docker", "compose", "unpause", "node1"], cwd=ROOT, check=True)
        assert session.execute(QUERY, timeout=10.0).one().data_center == "dc1"
        print("PASS: node1 replied after unpause")


if __name__ == "__main__":
    main()
