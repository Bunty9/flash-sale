#!/usr/bin/env bash
# End to end over HTTP on loopback: oha -> flashd -> Postgres. 10,000 tickets, one per request,
# every request a new buyer. With a target rate, oha measures latency from the intended send time.
#   ./07_http.sh                  run every scenario below
#   ./07_http.sh run NAME GATE ARBITER POOL QUEUE RATE CONNECTIONS SECONDS
set -uo pipefail; . "$(dirname "$0")/lib.sh"
OUT="$RES/07_http.tsv"; FLASHD="$BENCH/flashd/target/release/flashd"; PORT=8080
run() {
  local sc=$1 gate=$2 arb=$3 pool=$4 queue=$5 rate=$6 conns=$7 secs=$8
  seed 10000
  GATE=$gate ARBITER=$arb POOL=$pool QUEUE=$queue PORT=$PORT "$FLASHD" 2> "$RES/raw/http-$sc.flashd.log" & local pid=$!
  until curl -sf "http://127.0.0.1:$PORT/stats" >/dev/null; do sleep 0.2; done
  local q=(); [ "$rate" != max ] && q=(-q "$rate" --latency-correction)
  oha --no-tui --output-format json -z "${secs}s" -c "$conns" "${q[@]}" -m POST \
      --rand-regex-url "http://127.0.0.1:$PORT/claim/[0-9a-f]{32}" > "$RES/raw/http-$sc.json" 2> "$RES/raw/http-$sc.oha.err"
  local stats; stats=$(curl -s "http://127.0.0.1:$PORT/stats")
  kill $pid; wait $pid 2>/dev/null
  local led; led=$(psql -AXqt -F $'\t' <<'SQL'
WITH w AS (SELECT pg_xact_commit_timestamp(xmin) ts, qty FROM holds),
     s AS (SELECT coalesce(sum(qty), 0) sold, extract(epoch FROM max(ts) - min(ts)) * 1000 ms FROM w),
     gone AS (SELECT (SELECT count(*) FROM tickets WHERE status <> 'available') + (SELECT 10000 - remaining FROM counter) AS n)
SELECT sold, round(ms::numeric, 1), gone.n - sold FROM s, gone;
SQL
)
  python - "$RES/raw/http-$sc.json" <<'PY' | { read -r oha; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sc" "$gate" "$arb" "$pool" "$queue" "$rate" "$oha" "$led" "$stats"; } | tee -a "$OUT"
import json, sys
d = json.load(open(sys.argv[1])); s = d["summary"]; c = d.get("statusCodeDistribution", {}); p = d.get("latencyPercentiles", {})
other = sum(v for k, v in c.items() if k not in ("201", "410", "503")) + sum(d.get("errorDistribution", {}).values())
ms = lambda v: f"{(v or 0) * 1000:.2f}"
print("\t".join(str(x) for x in (f"{s['requestsPerSec']:.0f}", c.get("201", 0), c.get("410", 0), c.get("503", 0), other,
      ms(p.get("p50")), ms(p.get("p99")), ms(p.get("p99.9")), ms(s.get("slowest")))))
PY
}
if [ "${1:-}" = run ]; then shift; run "$@"; exit; fi
printf 'scenario\tgate\tarbiter\tpool\tqueue\ttarget_rps\tachieved_rps\thttp_201\thttp_410\thttp_503\tother\tp50_ms\tp99_ms\tp999_ms\tmax_ms\tledger_sold\tsellout_ms\tstock_minus_sold\taccepted\trejected_in_memory\trejected_busy\tsold_out_at_ledger\tconflicts\tdb_errors\taccept_p50_ms\taccept_p99_ms\n' > "$OUT"
for r in 1 2 3; do run gate_unit_100k_$r   on  unit    32  64  100000 1000 6; done
run gate_unit_50k                          on  unit    32  64  50000  1000 6
for r in 1 2 3; do run gate_unit_max_$r    on  unit    32  64  max    512  6; done
for r in 1 2; do run gate_unit_100k_pool64_$r on unit  64  128 100000 1000 6; done
run gate_unit_max_pool64                   on  unit    64  128 max    512  6
run gate_unit_100k_pool16                  on  unit    16  32  100000 1000 6
run gate_unit_max_pool16                   on  unit    16  32  max    512  6
run nogate_unit_100k                       off unit    32  0   100000 1000 8
run nogate_counter_100k                    off counter 256 0   100000 1000 12
run gate_counter_100k                      on  counter 32  64  100000 1000 12
