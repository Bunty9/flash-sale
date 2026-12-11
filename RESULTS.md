# Measured results

All numbers were produced on 11 and 12 December 2026 by one uninterrupted run of
[`bench/run_all.sh`](bench/run_all.sh) on the code in this repository. Nothing here is quoted from a
third party.

## Environment

| | |
|---|---|
| Machine | AMD Ryzen 7 3700X, 8 cores / 16 threads, 30 GB RAM |
| Disk | ESSENCORE NVMe Gen3 SSD (consumer drive, no power-loss protection), ext4 |
| Flush time | `pg_test_fsync`: `fdatasync` 1,201 operations per second, 832 µs each |
| OS | Ubuntu 26.04.1, Linux 7.0.0-48 |
| Postgres | 19.0 from conda-forge. `shared_buffers=2GB`, `max_wal_size=8GB`, `checkpoint_timeout=30min`, `track_commit_timestamp=on`. Everything else default, so `fsync=on` and `synchronous_commit=on` unless a row says otherwise |
| Redis | 8.12.2 |
| Service | `flashd`: Rust, axum 0.8, tokio-postgres, 6 worker threads |
| Load | `pgbench` 19.0, prepared statements, unix socket. `oha` 1.17.0 over loopback HTTP |

The 832 µs flush explains most of what follows. Anything that holds one lock across a flush
is limited to about 1,200 per second on this disk.

**Noise.** The machine was not idle: a 4-core virtual machine was using roughly two cores
throughout and a desktop session was open. Load generator, service and database shared the same 16
threads. Read every figure as a lower bound for this hardware. Repeated runs differ by 10 to 40%.

## 1. Claim rate by mechanism

10-second runs. Stock is large enough that nothing sells out. Durable commit unless stated. Claims
per second, with p99 latency in milliseconds in brackets. The requirement is 3,333 per second.

| Connections | Counter row, bare | Counter row, bare, async commit | Counter row | 64 bucket rows | Ticket rows, lowest free seat | Ticket rows, random start |
|---|---|---|---|---|---|---|
| 1 | 1,394 (1.9) | 28,724 (0.1) | 1,600 (2.1) | 1,200 (2.1) | 1,145 (2.2) | 1,230 (2.3) |
| 8 | 1,547 (20.4) | 32,556 (0.9) | 1,341 (23.4) | 6,283 (4.0) | 4,042 (3.7) | 4,998 (3.7) |
| 16 | 1,350 (57.0) | 23,516 (3.0) | 1,428 (54.8) | 11,057 (4.5) | 8,550 (3.8) | 8,952 (3.9) |
| 32 | 1,197 (129) | 17,158 (8.5) | 1,316 (126) | 15,090 (7.3) | 9,796 (7.6) | 14,629 (4.2) |
| 64 | 1,252 (252) | 11,377 (26.8) | 1,380 (224) | 18,530 (13.0) | 7,280 (40.2) | 20,830 (6.8) |
| 128 | 1,453 (473) | 7,848 (81.4) | 1,528 (423) | 25,747 (23.7) | 4,937 (225) | 20,553 (22.7) |
| 256 | 1,223 (1,062) | 6,257 (195) | 1,453 (947) | 23,705 (54.7) | 2,997 (1,317) | 19,004 (60.9) |

"Counter row, bare" is the single `UPDATE` with nothing else. Every other column is a complete
claim: it also inserts the hold row and maintains the per-buyer unique index.

## 2. Selling 10,000 tickets

Each run puts 10,000 tickets on sale and lets N connections claim one ticket each as fast as they
can. Sell-out time is from the first to the last winning commit, read from
`pg_xact_commit_timestamp`. Median, with the range.

| Mechanism | Connections | Runs | Sell-out time, median (range) | Every run within 3 s |
|---|---|---|---|---|
| Ticket rows, random start | 16 | 5 | 0.75 s (0.52 s to 0.84 s) | yes |
| Ticket rows, random start | 32 | 5 | 0.45 s (0.44 s to 0.46 s) | yes |
| Ticket rows, random start | 64 | 5 | 0.49 s (0.48 s to 0.54 s) | yes |
| Ticket rows, random start | 128 | 5 | 0.52 s (0.52 s to 0.56 s) | yes |
| Ticket rows, random start | 256 | 5 | 0.63 s (0.61 s to 0.78 s) | yes |
| Ticket rows, random start, 1 to 4 tickets per buyer | 64 | 5 | 0.27 s (0.23 s to 0.30 s) | yes |
| 64 bucket rows | 16 | 5 | 0.90 s (0.52 s to 1.66 s) | yes |
| 64 bucket rows | 32 | 5 | 0.79 s (0.31 s to 1.25 s) | yes |
| 64 bucket rows | 64 | 5 | 0.53 s (0.31 s to 0.96 s) | yes |
| 64 bucket rows | 128 | 5 | 0.57 s (0.38 s to 0.70 s) | yes |
| 64 bucket rows | 256 | 5 | 0.55 s (0.47 s to 0.60 s) | yes |
| Ticket rows, lowest free seat | 32 | 3 | 0.91 s (0.86 s to 0.99 s) | yes |
| Ticket rows, lowest free seat | 256 | 3 | 2.64 s (2.60 s to 2.78 s) | yes |
| Counter row | 64 | 3 | 3.09 s (3.02 s to 4.58 s) | **no** |

After each of these 64 sales: tickets sold = 10,000, stock removed minus tickets held
= 0, holds owning the wrong number of tickets = 0.

The runs are back to back and each one ends with every connection spinning on rejections, so the
machine's load average during this section was 32 to 83. The spread reflects that.

Once sold out, a rejection that reaches Postgres costs a round trip. In the random-start runs the
database answered a median of 8,404 rejections per second. The gate exists so that
this number does not matter.

## 3. End to end over HTTP

`oha` to `flashd` to Postgres on loopback. 10,000 tickets, one per request, every request a new
buyer. 201 is a ticket, 410 is sold out, 503 is "busy, retry". With a target rate, latency is
measured from each request's intended send time. "Accept" columns are the service's own timing of
successful claims, from admission to answer.

| Design | Pool / queue | Offered req/s | Got through | 201 | 410 | 503 | Other | p50 ms | p99 ms | p99.9 ms | Max ms | Sell-out | Accept p50 / p99 ms |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Gate + ticket rows | 32 / 64 | 100,000 | 99,877 | 10,000 | 500,027 | 89,830 | 6 | 0.7 | 9.3 | 19.6 | 60.4 | 0.99 s | 5.6 / 14.4 |
| Gate + ticket rows | 32 / 64 | 100,000 | 99,871 | 10,000 | 478,250 | 111,606 | 4 | 0.7 | 9.9 | 21.5 | 56.4 | 1.21 s | 7 / 20.2 |
| Gate + ticket rows | 32 / 64 | 100,000 | 99,877 | 10,000 | 497,202 | 92,767 | 3 | 0.7 | 8.6 | 21.1 | 58.8 | 1.02 s | 6 / 14 |
| Gate + ticket rows | 32 / 64 | 50,000 | 49,942 | 10,000 | 261,687 | 28,245 | 5 | 0.4 | 6.2 | 16.2 | 55.2 | 0.76 s | 4.1 / 11.2 |
| Gate + ticket rows | 32 / 64 | unthrottled | 255,586 | 10,000 | 1,246,358 | 278,678 | 506 | 1.8 | 6.0 | 14.9 | 43.1 | 1.52 s | 9.4 / 17.5 |
| Gate + ticket rows | 32 / 64 | unthrottled | 254,310 | 10,000 | 1,271,112 | 246,488 | 494 | 1.8 | 6.0 | 13.9 | 33.2 | 1.38 s | 8.6 / 16.1 |
| Gate + ticket rows | 32 / 64 | unthrottled | 254,860 | 10,000 | 1,257,969 | 262,813 | 508 | 1.8 | 6.0 | 14.4 | 60.0 | 1.43 s | 8.6 / 22.8 |
| Gate + ticket rows | 64 / 128 | 100,000 | 99,868 | 10,000 | 512,079 | 77,882 | 2 | 0.7 | 14.3 | 24.0 | 65.6 | 0.88 s | 10.3 / 42.1 |
| Gate + ticket rows | 64 / 128 | 100,000 | 99,885 | 10,000 | 509,823 | 80,047 | 5 | 0.7 | 15.2 | 25.6 | 67.4 | 0.91 s | 10.5 / 50.1 |
| Gate + ticket rows | 64 / 128 | unthrottled | 252,700 | 10,000 | 1,346,282 | 161,716 | 509 | 1.7 | 6.2 | 20.6 | 89.5 | 1.12 s | 12.9 / 64.5 |
| Gate + ticket rows | 16 / 32 | 100,000 | 99,882 | 10,000 | 488,147 | 101,751 | 5 | 0.7 | 4.3 | 13.1 | 52.5 | 1.11 s | 3.1 / 7.3 |
| Gate + ticket rows | 16 / 32 | unthrottled | 252,384 | 10,000 | 961,090 | 544,705 | 508 | 1.8 | 5.8 | 12.6 | 60.3 | 2.50 s | 7.7 / 14.5 |
| No gate, ticket rows | 32 / none | 100,000 | 14,839 | 10,000 | 108,841 | 0 | 250 | 4,109 | 6,812 | 6,830 | 6,835 | 0.58 s | 51.3 / 64.3 |
| No gate, counter row | 256 / none | 100,000 | 15,042 | 10,000 | 170,608 | 0 | 372 | 7,925 | 10,170 | 10,210 | 10,224 | 5.97 s | 200.1 / 200.1 |
| Gate + counter row | 32 / 64 | 100,000 | 99,942 | 10,000 | 574,564 | 615,399 | 3 | 0.6 | 3.8 | 67.5 | 274 | 6.25 s | 33.2 / 130 |

Notes:

- The unthrottled rows are closed-loop: the generator sends as fast as responses return, so their
  latency figures are not corrected for queueing at the client. A few hundred requests in each were
  cut off when the run ended and appear under "other".
- End-to-end sell-out is slower than the database alone (section 2) because the load generator and
  the service take CPU from Postgres on the same machine.
- Pool size: at 100,000 requests per second, 16, 32 and 64 connections sold out in 1.11 s, 0.99 to 1.21 s and 0.88 to 0.91 s. Unthrottled, they took 2.50 s, 1.38 to 1.52 s and 1.12 s. A pool of 16 is too small here; 32 and 64 are close.
- Without the gate the service accepted only about 15,000 of the 100,000 requests per second offered, and the median request waited 4 to 8 seconds. The tickets still sold correctly.

## 4. One long transaction left open

One idle `REPEATABLE READ` session held open for the whole 20-second run, 32 connections.

| Mechanism | Commit | Without, claims/s | With, claims/s | With, last 3 s | Rate kept |
|---|---|---|---|---|---|
| Counter row, bare | async | 16,973 | 8,887 | 5,347 | 52% |
| Counter row, bare | durable | 2,037 | 2,240 | 2,762 | 100% |
| 64 bucket rows | durable | 25,804 | 18,839 | 13,572 | 73% |
| Ticket rows, lowest free seat | durable | 10,883 | 3,225 | 1,913 | 30% |
| Ticket rows, random start | durable | 20,696 | 21,334 | 19,022 | 100% |

The durable counter row is already limited by the flush, so the long transaction has nothing left
to take from it.

## 5. Correctness under concurrency

| Test | What ran | Result |
|---|---|---|
| C1 | `UPDATE ... WHERE seq IN (SELECT ... LIMIT 3 FOR UPDATE SKIP LOCKED)`, 16 clients, four planner configurations | 20,001 statements under 3 plans: the most rows any one statement took was 3. Under the forced nested-loop plan: 16 of 16 clients hit the 3 s statement timeout |
| C2 | Replay storm: 64 clients, 156,490 requests drawn from 3,000 idempotency keys, 10,000 tickets | 3,000 holds for 3,000 keys, 7,500 tickets held. Audit clean |
| C3a | First-draft lifecycle (expiry inside the claim, confirm per ticket). 25 ms holds, 48 clients, 400 seats, 15 s | 27,612 holds, **12 partly confirmed** |
| C3b | Final lifecycle (compare-and-set on the hold row, janitor every 2 ms). 25 ms holds, 48 clients, 60,000 seats, 15 s | 26,655 holds: 11,948 confirmed, 14,707 expired, 0 left held. Expired holds still owning tickets: 0. Audit clean |

"Audit clean" means every error column of the `ledger_audit` view is zero and tickets taken equals
seats in live holds.

## 6. Crash durability

32 client threads claim for 4 seconds, then every sandbox Postgres process is killed with
`kill -9` at the same instant. After recovery, the hold ids that clients had been told about are
looked up in the ledger.

| Commit mode | Acknowledged | Claims/s | Found after crash | Lost | Recovery |
|---|---|---|---|---|---|
| durable | 38,191 | 8,151 | 38,191 | 0 | 0.72 s |
| durable | 37,382 | 8,879 | 37,382 | 0 | 0.72 s |
| durable | 36,039 | 8,554 | 36,039 | 0 | 0.62 s |
| `synchronous_commit=off` | 43,933 | 10,437 | 43,228 | **705** | 0.72 s |
| `synchronous_commit=off` | 46,100 | 10,948 | 46,073 | **27** | 0.82 s |

The client here is a Python script, which is why the durable rate is lower than in section 1. This
test kills processes. It does not cut power, so it says nothing about the drive's own write cache.

## 7. Redis as a gate

Lua check-and-decrement on one key. `redis-benchmark` with 4 client threads.

| Persistence | Connections | Pipeline | Case | Calls/s | p50 ms | p99 ms |
|---|---|---|---|---|---|---|
| none | 50 | 1 | accept | 78,407 | 0.591 | 1.143 |
| none | 1,000 | 1 | accept | 67,700 | 14.527 | 17.855 |
| none | 50 | 16 | accept | 234,962 | 3.031 | 6.079 |
| none | 1,000 | 1 | reject | 76,840 | 12.295 | 17.471 |
| aof-everysec | 50 | 1 | accept | 67,769 | 0.687 | 1.375 |
| aof-everysec | 1,000 | 1 | accept | 68,871 | 14.151 | 18.495 |
| aof-always | 50 | 1 | accept | 42,052 | 1.079 | 2.959 |
| aof-always | 1,000 | 1 | accept | 61,369 | 14.839 | 19.919 |

With the key missing the script returns -2, so an empty Redis refuses every request
instead of selling everything. Redis failover was not tested.

## What was not measured

- More than one machine. Load, service and database shared one box; a deployment would not.
- Arrival rates above what one box could generate and absorb.
- Postgres replication or failover. A synchronous standby adds a network round trip to every commit.
- Power loss, as opposed to killing processes.
- Assigned seating, admission fairness, the waiting room, payment.
- Server-grade storage. A drive with a 20 to 50 µs flush would raise every durable figure.
- Sales lasting more than a few seconds, where vacuum and index bloat start to matter.
- Variance. Most cells are one run; the sell-out and main HTTP rows are 3 to 5.
