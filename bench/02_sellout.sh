#!/usr/bin/env bash
# The challenge itself: 10,000 tickets, N connections claiming as fast as they can.
# Sell-out time = first to last winning COMMIT (pg_xact_commit_timestamp of the hold rows).
# A ledger audit runs after every sale.
set -euo pipefail; . "$(dirname "$0")/lib.sh"
OUT="$RES/02_sellout.tsv"
printf 'mechanism\tclients\trep\tsold\tsellout_ms\tclaims_per_s\tholds\tholds_wrong_ticket_count\tstock_minus_sold\tdb_reject_tps\tload1\n' > "$OUT"
sell() { # NAME SCRIPT SECONDS CLIENTS...
  local name=$1 script=$2 secs=$3; shift 3
  for c in "$@"; do for rep in $(seq 1 ${REPS:-5}); do
    local j=$(( c < 8 ? c : 8 )) tag="$RES/raw/sell-$name-c$c-$rep"
    seed 10000
    pgbench -n -M prepared -f "$PGB/$script" -c "$c" -j "$j" -T "$secs" -P 1 > "$tag.out" 2> "$tag.progress" || true
    local rej=$(awk '/progress/{v=$4} END{print v}' "$tag.progress")  # last second: every request is a rejection
    psql -AXqt -F $'\t' <<SQL | sed "s/^/$name\t$c\t$rep\t/; s/\$/\t$rej\t$(load1)/" | tee -a "$OUT"
WITH w AS (SELECT pg_xact_commit_timestamp(xmin) ts, qty FROM holds),
     s AS (SELECT coalesce(sum(qty), 0) sold, extract(epoch FROM max(ts) - min(ts)) * 1000 ms, count(*) holds FROM w),
     gone AS (SELECT (SELECT count(*) FROM tickets WHERE status <> 'available')
                   + (SELECT 10000 - sum(remaining) FROM buckets)
                   + (SELECT 10000 - remaining FROM counter) AS n)
SELECT sold, round(ms::numeric, 1), round((sold / nullif(ms, 0) * 1000)::numeric, 0), holds,
       CASE WHEN '$name' LIKE 'unit%' THEN (SELECT holds_with_wrong_ticket_count FROM ledger_audit) ELSE 0 END,
       gone.n - sold
  FROM s, gone;
SQL
  done; done
}
REPS=${REPS_SLOW:-3} sell unit_lowest  unit_lowest.sql       7 32 256
sell unit_random                       unit_random.sql       3 16 32 64 128 256
sell unit_random_qty1to4               unit_random_mixed.sql 3 64
sell bucket64                          bucket_full.sql       3 16 32 64 128 256
REPS=${REPS_SLOW:-3} sell counter_full counter_full.sql     12 64
