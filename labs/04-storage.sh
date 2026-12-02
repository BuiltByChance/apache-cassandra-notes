#!/bin/sh
# Run inside the single-node lab container. See notes/04-storage.md.
set -eu

query="SELECT state, amount_cents FROM review_storage.order_state WHERE id = 'O-101';"
show_files() {
    nodetool getsstables review_storage order_state O-101
}

printf '\n[1] Initial write and local memory\n'
cqlsh -f "${LAB_DIR:-/labs}/04-storage.cql"
cqlsh -e "$query"
ls "${CASSANDRA_DATA_ROOT:-/var/lib/cassandra}/commitlog/"
nodetool tablestats review_storage.order_state

printf '\n[2] First flush\n'
nodetool flush review_storage order_state
show_files
nodetool tablestats review_storage.order_state

printf '\n[3] New state in memory, original amount on disk\n'
cqlsh -e "UPDATE review_storage.order_state SET state = 'PAID' WHERE id = 'O-101';"
cqlsh -e "$query"
nodetool flush review_storage order_state
show_files

printf '\n[4] Column deletion and an older arriving write\n'
stamp_output=$(cqlsh -e "SELECT WRITETIME(amount_cents) FROM review_storage.order_state WHERE id = 'O-101';")
base_us=$(printf '%s\n' "$stamp_output" | awk '/^[[:space:]]*[0-9]+[[:space:]]*$/ {print $1}')
test -n "$base_us"
cqlsh -e "DELETE amount_cents FROM review_storage.order_state USING TIMESTAMP $((base_us + 2)) WHERE id = 'O-101';"
cqlsh -e "UPDATE review_storage.order_state USING TIMESTAMP $((base_us + 1)) SET amount_cents = 1 WHERE id = 'O-101';"
cqlsh -e "$query"
nodetool flush review_storage order_state
show_files

printf '\n[5] Major compaction on the exercise table only\n'
nodetool compact review_storage order_state
show_files
cqlsh -e "$query"
