# Sourced by every script. Binaries, data, logs and results all live under $SB; nothing else is touched.
export BENCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SB="${FLASH_SB:-$HOME/sandbox/flash-sale}"
export PATH="$SB/env/bin:$SB/tools/bin:$HOME/.cargo/bin:$PATH"
export PGDATA="$SB/pgdata" PGHOST="$SB/run" PGPORT=54329 PGDATABASE=flash PGUSER="$USER"
export RES="$SB/results"
ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
