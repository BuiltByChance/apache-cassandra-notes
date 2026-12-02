#!/bin/sh
# This lab owns its two review_ops tables. Run in the single-node container.
set -eu

check_amount() {
    table=$1
    expected=$2
    result=$(cqlsh -e "SELECT amount_cents FROM review_ops.$table WHERE id = 'P-7';")
    printf '%s\n' "$result"
    if ! printf '%s\n' "$result" | grep -Eq "^[[:space:]]*$expected[[:space:]]*$"; then
        printf 'Expected %s in review_ops.%s\n' "$expected" "$table" >&2
        exit 1
    fi
}

cqlsh -f "${LAB_DIR:-/labs}/06-operations.cql"
check_amount payment 4200
empty=$(cqlsh -e "SELECT amount_cents FROM review_ops.payment_recovered WHERE id = 'P-7';")
printf '%s\n' "$empty"
printf '%s\n' "$empty" | grep -Fq '(0 rows)'

# Each rerun gets a fresh tag even after an interrupted attempt.
tag="review-payment-$(cat /proc/sys/kernel/random/uuid)"
printf 'Snapshot tag: %s\n' "$tag"
nodetool snapshot -t "$tag" --table payment review_ops
nodetool listsnapshots
set -- "${CASSANDRA_DATA_ROOT:-/var/lib/cassandra}"/data/review_ops/payment-*/snapshots/"$tag"
if [ "$#" -ne 1 ] || [ ! -f "$1/manifest.json" ] || [ ! -f "$1/schema.cql" ]; then
    printf 'Expected one payment snapshot directory with schema and manifest\n' >&2
    exit 1
fi
snapshot_dir=$1
ls "$snapshot_dir"

cqlsh -e "UPDATE review_ops.payment SET amount_cents = 4300 WHERE id = 'P-7';"
# Copy the SSTables, retaining the snapshot's original level and repair metadata.
nodetool import --copy-data --keep-level --keep-repaired review_ops payment_recovered "$snapshot_dir"
printf '\nLive table, then recovered table\n'
check_amount payment 4300
check_amount payment_recovered 4200
nodetool clearsnapshot -t "$tag" review_ops
printf 'PASS: live=4300 recovered=4200\n'
