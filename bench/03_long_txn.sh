#!/usr/bin/env bash
# One forgotten REPEATABLE READ session held open for the whole run.
set -euo pipefail; . "$(dirname "$0")/lib.sh"
OUT="$RES/03_long_txn.tsv"; S=${SECS:-20}; C=${C:-32}
printf 'mechanism\tsync_commit\tlong_txn\ttps_avg\ttps_first3s\ttps_last3s\tp99_ms\n' > "$OUT"
one() { # NAME SCRIPT SYNC yes|no
  seed 600000
  local pid=
  if [ "$4" = yes ]; then
    psql -qXc "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM events; SELECT pg_sleep($((S + 6))); COMMIT" >/dev/null 2>&1 & pid=$!
    sleep 1
  fi
  OUT="$RES/raw/lt.row" run_pgbench "lt-$1-$4" "$2" $C $S "$3" >/dev/null
  if [ -n "$pid" ]; then
    psql -qXAtc "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep%' AND pid <> pg_backend_pid()" >/dev/null
    wait $pid 2>/dev/null || true
  fi
  local prog="$RES/raw/lt-$1-$4-c$C-$3.progress" row; row=$(tail -1 "$RES/raw/lt.row")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$3" "$4" "$(cut -f4 <<<"$row")" \
    "$(awk '/progress/{n++; if (n <= 3) s += $4} END{printf "%.0f", s / 3}' "$prog")" \
    "$(awk '/progress/{v[++n] = $4} END{printf "%.0f", (v[n] + v[n-1] + v[n-2]) / 3}' "$prog")" \
    "$(cut -f8 <<<"$row")" | tee -a "$OUT"
}
for long in no yes; do
  one counter_bare counter_bare.sql off $long
  one counter_bare counter_bare.sql on  $long
  one bucket64     bucket_full.sql  on  $long
  one unit_lowest  unit_lowest.sql  on  $long
  one unit_random  unit_random.sql  on  $long
done
