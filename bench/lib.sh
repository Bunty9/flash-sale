# Shared helpers.
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
mkdir -p "$RES/raw"
PGB="$BENCH/sql/pgbench"
seed() { psql -qXc "CALL seed_bench($1)" -c "VACUUM (ANALYZE) tickets, holds, counter, buckets" -c "CHECKPOINT"; }
load1() { cut -d' ' -f1 /proc/loadavg; }
header() { printf 'mechanism\tclients\tsync_commit\ttps\ttxns\tp50_ms\tp95_ms\tp99_ms\tp999_ms\tmax_ms\tload1\n' > "$OUT"; }
# run_pgbench NAME SCRIPT CLIENTS SECONDS [on|off] : one row appended to $OUT
run_pgbench() {
  local name=$1 script=$2 c=$3 secs=$4 sync=${5:-on} j=$(( $3 < 8 ? $3 : 8 ))
  local tag="$RES/raw/$name-c$c-$sync"
  rm -f "$tag".log.*
  PGOPTIONS="-c synchronous_commit=$sync" pgbench -n -M prepared -f "$PGB/$script" -c "$c" -j "$j" -T "$secs" \
    -P 1 -l --log-prefix="$tag.log" > "$tag.out" 2> "$tag.progress" || echo "pgbench exit $?" >> "$tag.out"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$c" "$sync" "$(awk '/^tps = /{print $3}' "$tag.out")" \
    "$(python "$BENCH/percentiles.py" "$tag.log")" "$(load1)" | tee -a "$OUT"
  rm -f "$tag".log.*
}
