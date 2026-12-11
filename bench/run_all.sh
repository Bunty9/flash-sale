#!/usr/bin/env bash
# Everything, in order. About 35 minutes. Results land in $SB/results as TSV.
cd "$(dirname "$0")" && . ./env.sh
SECS=5 CLIENTS="32 64" ./01_steady.sh >/dev/null   # warm-up, discarded: a fresh cluster is still creating WAL files
./01_steady.sh && ./02_sellout.sh && ./03_long_txn.sh && ./04_correctness.sh
printf 'sync_commit\tacknowledged\tclaims_per_s\tfound_after_crash\tlost\tcommitted_but_unacknowledged\tledger_inconsistencies\trecovery_s\n' > "$RES/05_crash.tsv"
for mode in on on on off off; do python 05_crash.py $mode >> "$RES/05_crash.tsv"; done
./06_redis.sh && ./07_http.sh
