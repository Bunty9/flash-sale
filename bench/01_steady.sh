#!/usr/bin/env bash
# Steady-state claim rate per mechanism across connection counts. Stock is large, so nothing sells out.
set -euo pipefail; . "$(dirname "$0")/lib.sh"
OUT="$RES/01_steady.tsv"; header
SECS=${SECS:-10}; POOL=${POOL:-400000}
for c in ${CLIENTS:-1 8 16 32 64 128 256}; do
  seed $POOL; run_pgbench counter_bare counter_bare.sql $c $SECS on
  seed $POOL; run_pgbench counter_bare counter_bare.sql $c $SECS off
  seed $POOL; run_pgbench counter_full counter_full.sql $c $SECS on
  seed $POOL; run_pgbench bucket64     bucket_full.sql  $c $SECS on
  seed $POOL; run_pgbench unit_lowest  unit_lowest.sql  $c $SECS on
  seed $POOL; run_pgbench unit_random  unit_random.sql  $c $SECS on
done
