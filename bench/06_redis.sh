#!/usr/bin/env bash
# Redis as a gate: atomic check-and-decrement in Lua on one key. A missing key refuses (fails closed).
set -uo pipefail; . "$(dirname "$0")/lib.sh"
OUT="$RES/06_redis.tsv"; P=63799; D="$SB/redis"; mkdir -p "$D"
LUA='local s = tonumber(redis.call("GET", KEYS[1])) if s == nil then return -2 end if s < tonumber(ARGV[1]) then return -1 end return redis.call("DECRBY", KEYS[1], ARGV[1])'
printf 'persistence\tconnections\tpipeline\tcase\tcalls_per_s\tp50_ms\tp99_ms\n' > "$OUT"
start() { redis-server --port $P --bind 127.0.0.1 --dir "$D" --daemonize yes --logfile "$D/redis.log" "$@" >/dev/null; sleep 0.5; }
stop() { redis-cli -p $P shutdown nosave >/dev/null 2>&1; sleep 0.5; rm -rf "$D"/*; }
run() { # LABEL CONNECTIONS PIPELINE CASE STOCK
  redis-cli -p $P set stock "$5" >/dev/null
  local sha; sha=$(redis-cli -p $P script load "$LUA")
  redis-benchmark -p $P -n ${N:-1000000} -c "$2" -P "$3" --threads 4 --csv evalsha "$sha" 1 stock 1 2>/dev/null | tail -1 | \
    awk -F, -v a="$1" -v b="$2" -v c="$3" -v d="$4" '{gsub(/"/, ""); printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", a, b, c, d, $2, $5, $7}' | tee -a "$OUT"
}
start --save "" --appendonly no
run none 50 1 accept 2000000000; run none 1000 1 accept 2000000000; run none 50 16 accept 2000000000; run none 1000 1 reject 0
redis-cli -p $P del stock >/dev/null
printf 'missing_key_returns\t%s\n' "$(redis-cli -p $P eval "$LUA" 1 stock 1)" | tee "$RES/06_redis_missing_key.tsv"
stop; start --save "" --appendonly yes --appendfsync everysec
run aof-everysec 50 1 accept 2000000000; run aof-everysec 1000 1 accept 2000000000
stop; start --save "" --appendonly yes --appendfsync always
N=200000 run aof-always 50 1 accept 2000000000; N=200000 run aof-always 1000 1 accept 2000000000
stop
