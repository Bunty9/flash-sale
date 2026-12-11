# bench

The code behind [`../RESULTS.md`](../RESULTS.md). Everything it installs, writes or starts lives
under one directory (`~/sandbox/flash-sale`, or `$FLASH_SB`): its own Postgres and Redis binaries,
its own data directory, port 54329. No root, no Docker, and it does not touch any other Postgres on
the machine.

| File | What it is |
|---|---|
| `sql/schema.sql` | **The design**: tables, `claim()`, `confirm_hold()`, `expire_holds()`, `ledger_audit` |
| `sql/variants.sql` | What the design was compared against: counter row, 64 buckets, lowest-seat claim, first-draft lifecycle |
| `sql/pgbench/` | One pgbench script per workload |
| `flashd/` | The app server from the design document: gate plus ledger call, about 200 lines of Rust |
| `01_steady.sh` | Claim rate per mechanism across connection counts |
| `02_sellout.sh` | Sell 10,000 tickets; time it; audit the ledger |
| `03_long_txn.sh` | The same claims with one long transaction left open |
| `04_correctness.sh` | Plan-dependence of the one-statement claim, replay storm, confirm racing expiry |
| `05_crash.py` | `kill -9` the database mid-sale; compare acknowledged holds with the ledger |
| `06_redis.sh` | Lua check-and-decrement rate |
| `07_http.sh` | End to end over HTTP with `oha`, with and without the gate |
| `run_all.sh` | All of the above, about 35 minutes |
| `pg.sh`, `env.sh`, `lib.sh`, `percentiles.py` | Sandbox lifecycle and shared helpers |

## Run it

Needs `mamba` or `conda`, `cargo`, and `curl`.

```bash
mamba create -y -p ~/sandbox/flash-sale/env -c conda-forge "postgresql>=17" redis-server psycopg
cargo install oha --locked --root ~/sandbox/flash-sale/tools
(cd flashd && cargo build --release)

./pg.sh init          # creates the cluster, starts it, loads sql/schema.sql and sql/variants.sql
./run_all.sh          # or any single script
./pg.sh stop
```

Results are written as TSV to `~/sandbox/flash-sale/results/`. To remove every trace:
`./pg.sh stop; rm -rf ~/sandbox/flash-sale`.

One scenario by hand:

```bash
./07_http.sh run my_run on unit 32 64 100000 1000 6
#                name   gate arbiter pool queue rate connections seconds
```
