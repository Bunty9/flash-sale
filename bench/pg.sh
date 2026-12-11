#!/usr/bin/env bash
# pg.sh init|start|stop|kill9|status : the sandbox's own Postgres, on its own port and data directory.
set -euo pipefail
. "$(dirname "$0")/env.sh"
case "${1:-status}" in
  init)
    [ -d "$PGDATA" ] && { echo "$PGDATA already exists"; exit 1; }
    mkdir -p "$SB/run" "$SB/logs" "$RES/raw"
    initdb -D "$PGDATA" --auth=trust --encoding=UTF8 --locale=C >/dev/null
    cat >> "$PGDATA/postgresql.conf" <<CONF
listen_addresses = '127.0.0.1'
port = $PGPORT
unix_socket_directories = '$SB/run'
max_connections = 1100
shared_buffers = 2GB
max_wal_size = 8GB
checkpoint_timeout = 30min
track_commit_timestamp = on
log_min_messages = warning
CONF
    pg_ctl -D "$PGDATA" -l "$SB/logs/pg.log" -w start >/dev/null
    createdb flash
    psql -qX -v ON_ERROR_STOP=1 -f "$BENCH/sql/schema.sql" -f "$BENCH/sql/variants.sql"
    ;;
  start) pg_ctl -D "$PGDATA" -l "$SB/logs/pg.log" -w start >/dev/null ;;
  stop)  pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null ;;
  kill9) # hard crash: postmaster and every backend at once. Only this sandbox's own processes.
    pids="$(head -1 "$PGDATA/postmaster.pid") $(pgrep -P "$(head -1 "$PGDATA/postmaster.pid")" | tr '\n' ' ')"
    kill -9 $pids 2>/dev/null
    for p in $pids; do while kill -0 "$p" 2>/dev/null; do sleep 0.05; done; done ;;
  status) pg_ctl -D "$PGDATA" status ;;
esac
