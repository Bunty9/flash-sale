# Flash-sale inventory: 10,000 tickets in 3 seconds, none oversold

Design document for challenge 2: *sell 10,000 concert tickets in 3 seconds without overselling or
locking the entire database on every request.*

| In this repo | |
|---|---|
| `README.md` | This document |
| [`RESULTS.md`](RESULTS.md) | The full measurements behind every number quoted here, with method and limits |
| [`bench/`](bench/) | The schema, the service and the scripts that produced those measurements |

## 1. Summary

The sale is a small write load inside a very large reject load. Ten thousand tickets in three
seconds is 3,333 commits per second. The same three seconds may bring a million requests, and all
but ten thousand of them must be told "no". The design therefore has two parts with different jobs.

1. **A ledger that cannot oversell.** Postgres holds one row per ticket. A buyer claims rows with
   `SELECT ... FOR UPDATE SKIP LOCKED`, starting from a random seat, in one short transaction. No
   request waits on a row another request has locked, there is no shared counter, and a ticket row
   can carry only one hold.
2. **A gate that keeps rejections away from the ledger.** Each app server keeps a sold-out flag in
   memory and admits only as many requests as its small connection pool can serve. Everyone else
   gets an answer from memory, without a database round trip.

Everything in front of the ledger is allowed to be wrong, as long as it is wrong towards selling too
few. Only the ledger decides a sale.

I built both parts and measured them on one 8-core desktop with a consumer SSD (section 9):

- Over HTTP at 100,000 requests per second, exactly 10,000 tickets sold in 1.02 s
  (median of 3 runs), with request p99 of 8.6 to 9.9 ms.
- At the most the box could generate, 254,310 to 255,586 requests per second, sell-out took
  1.38 s to 1.52 s.
- 79 complete sales were run and audited. Every one sold exactly 10,000 tickets.
- A single counter row, the obvious design, managed 1,316 to 1,600 durable commits per second on
  this disk and took 3.02 s to 4.58 s to sell out. It fails the requirement.
- Testing overturned two parts of my first draft (section 9.5). Both are fixed in what follows.

Not covered by measurement: more than one machine, database failover, the waiting room, fairness
and payment. Those parts are design reasoning and are marked as such.

## 2. The problem and what I assumed

How I read the three requirements:

- **"Sell" means a durable, acknowledged hold.** Inside the three seconds each winner gets a
  committed reservation and an answer saying so. Payment follows within the hold's lifetime. Card
  authentication alone can take longer than the whole sale, so no system can take 10,000 payments
  in three seconds; Stripe's documentation describes this same split for ticket sellers [5].
- **"Without overselling" is an invariant, not a target.** No crash, retry, race or failover may
  break it. Selling 9,990 and releasing ten later is acceptable. Selling 10,001 is not.
- **"Without locking the entire database on every request"** rules out a table lock, and also the
  subtler version: one row that every request queues behind. I take it further and require that a
  rejected request does not reach the database at all.

| Assumption | Value | Basis |
|---|---|---|
| Inventory | 10,000 general-admission tickets, one event | The brief |
| Tickets per buyer | 1 to 4, all or nothing, one live hold per buyer | My choice; the limit is one constraint |
| Arrival rate at open | 100,000 to 1,000,000 requests per second | Assumed. I found no published per-second profile of a real on-sale |
| Claim rate needed | 3,333 per second; design for 5,000 | The brief, plus margin |
| Durability | An acknowledged hold survives a process crash. With a synchronous standby it survives losing the machine | Measured for the first, not for the second |
| Stack | Postgres ledger, Rust app servers, CDN with a waiting room. Redis is optional | Section 4 |

Out of scope: seat maps and best-available search (a variant is sketched in section 10), pricing,
resale, and bot detection beyond what the architecture itself provides.

## 3. Where the difficulty is

**Commits.** If one lock or one thread serialises every sale, each sale has 300 microseconds, and
that budget must include making it durable. The disk I tested on takes 832 microseconds
per flush. Any design that holds one lock across the flush is therefore capped near 1,200 sales per
second on that disk, whatever else it does. A faster disk moves the number, not the shape.

**Rejections.** At 100,000 requests per second, 96.7% of the first three seconds' traffic must be
refused, and everything after that. At a million it is 99.7%. If every refusal costs a database
round trip, the database spends the sale saying no. Section 9.3 shows what that looks like: with
the gate removed, the same ledger let only 14,839 of 100,000 offered requests per
second through, and the median request waited 4.11 s.

So the two halves of the design answer two different questions. The ledger answers "can 3,333
buyers per second each take a ticket without queuing behind each other?" The gate answers "can the
other 97% be turned away without touching the ledger?"

## 4. Options considered

### 4.1 Where the count lives

I implemented each candidate with the same hold insert and measured it on the same machine.
Durable commit, claims per second, by number of database connections. The target is 3,333.

| Connections | Counter row | 64 bucket rows | Ticket rows, lowest free seat | **Ticket rows, random start** |
|---|---|---|---|---|
| 16 | 1,428 | 11,057 | 8,550 | 8,952 |
| 32 | 1,316 | 15,090 | 9,796 | 14,629 |
| 64 | 1,380 | 18,530 | 7,280 | 20,830 |
| 128 | 1,528 | 25,747 | 4,937 | 20,553 |
| 256 | 1,453 | 23,705 | 2,997 | 19,004 |

- **One counter row** (`UPDATE ... SET remaining = remaining - 1 WHERE remaining >= 1`) is correct:
  Postgres re-checks the `WHERE` clause after waiting for the row lock [2]. It is also serial. The
  lock is held until the commit is flushed, so the rate is the flush rate. Adding connections only
  lengthens the queue. A Postgres contributor's 2026 talk reports the same shape: 800 transactions
  per second on a contended row, 80,000 once the flush is taken out of the lock [8].
- **64 bucket rows** spread that queue and were the fastest thing I measured. But a bucket is still
  a count: the hold and the decrement are two facts that must be kept in step, the last tickets
  need probing across buckets, and there is no seat identity.
- **One row per ticket, lowest free seat first** was my first draft. It is fine at 32 connections
  and collapses beyond that, because every claimer starts at the same place in the index and steps
  over every row some other claimer has locked.
- **One row per ticket, random start seat** is the design. Each claimer begins at a random seat
  number and wraps around once. Nobody queues, the commit flush is shared between concurrent
  claims, and the rate stays above target at every connection count I tried.

I chose ticket rows over buckets even though buckets were somewhat faster, because the ticket row
makes overselling structurally impossible instead of arithmetically avoided: a row has one
`hold_id` column. There is nothing to reconcile. Shopify describes moving its inventory
reservations from a Redis counter to this row-per-unit model for the same reason: the reservation
and the ledger "lived in two different systems" and could not be changed in one atomic step [4].

### 4.2 The architecture around it

| | A. Postgres ledger, gate in each app server | B. Redis gate in front of the same ledger | C. Single-writer sequencer |
|---|---|---|---|
| What prevents overselling | A ticket row is claimed once, in a transaction | The same ledger. Redis is only a hint | One thread owns the stock and journals before replying |
| How a rejection is made cheap | In-memory flag and bounded admission | Redis script, then the in-memory flag | In-memory check |
| Can two stores disagree | No. There is one store | Yes: Redis count against the ledger | Yes: the log against the order store |
| Cost to run | Lowest | Medium | Highest: a custom stateful service |

**Decision: A.** B is the growth path for when many app servers need one shared count, and section
10 says how to add it safely. C has the most headroom and is out of proportion for 10,000 tickets.

Redis is not the ledger in any option. Its own documentation says that even with `WAIT`,
"acknowledged writes can still be lost during a failover" [3]. A lost decrement leaves the counter
too high, which is the overselling direction. Measured here, a Redis Lua decrement runs at
67,700 to 78,407 calls per second, so speed is not the objection. Trust is.

I also considered writing every request to a queue and deciding later. It gives good back-pressure,
but the buyer no longer learns within the sale whether they have a ticket, and the consumer of the
queue still needs the same ledger. I did not research it further.

## 5. The design

### 5.1 Request path

```mermaid
flowchart LR
  B([Buyers]) --> E["CDN and waiting room<br/>static sale page<br/>shuffled pre-queue<br/>signed admission token"]
  E --> A["App server<br/>1. sold-out flag in memory<br/>2. bounded admission<br/>3. pool of 32 connections"]
  A -->|"claim()"| L[("Postgres ledger<br/>one row per ticket")]
  A -.->|"410 sold out, 503 busy<br/>answered from memory"| B
  L --> P["Payment provider<br/>authorise, then capture"]
  L --> O["Outbox<br/>email, ticket issue"]
```

Only the app server and the ledger are built and measured. The waiting room, payment and outbox
are designed in sections 6 and 7.

### 5.2 Data model

The full file is [`bench/sql/schema.sql`](bench/sql/schema.sql). The two tables that matter:

```sql
CREATE TABLE tickets (
  event_id int NOT NULL,
  seq int NOT NULL,                       -- ticket number, 1..capacity
  status text NOT NULL DEFAULT 'available' CHECK (status IN ('available', 'held', 'confirmed')),
  hold_id uuid,                           -- at most one hold can own a ticket
  PRIMARY KEY (event_id, seq)
);
CREATE INDEX tickets_available ON tickets (event_id, seq) WHERE status = 'available';

CREATE TABLE holds (
  id uuid PRIMARY KEY,                    -- the client's idempotency key
  event_id int NOT NULL,
  buyer_id bigint NOT NULL,
  qty smallint NOT NULL CHECK (qty BETWEEN 1 AND 8),
  status text NOT NULL DEFAULT 'held' CHECK (status IN ('held', 'confirmed', 'expired')),
  expires_at timestamptz NOT NULL
);
CREATE UNIQUE INDEX holds_one_live_per_buyer ON holds (event_id, buyer_id)
  WHERE status IN ('held', 'confirmed');
```

Four decisions are encoded here:

- **Capacity is the number of ticket rows.** There is no "remaining" number to get wrong.
- **The idempotency key is the hold's primary key.** A retried request collides on the key and is
  given the first answer. No separate idempotency table.
- **The per-buyer limit is a unique index**, not a check in application code.
- **No foreign keys onto the event or the hold.** A foreign-key check takes a shared lock on the
  parent row. Pointing every claim at the single event row would rebuild the hot spot the design
  removes. This is reasoning from how Postgres implements the check; I did not measure it. A
  `ledger_audit` view checks the same relationships after the fact.

### 5.3 The claim

Trimmed from `claim()` in the schema file:

```sql
-- 1. Lock, starting at a random seat r and wrapping once. Nothing is written yet.
SELECT array_agg(seq) INTO seats FROM (
  SELECT seq FROM tickets
   WHERE event_id = p_event AND status = 'available' AND seq >= r
   ORDER BY seq LIMIT p_qty FOR UPDATE SKIP LOCKED) s;
-- (if short, the same query again with seq < r)

-- 2. Not enough seats: answer sold_out or short. The locks drop at commit; nothing was written.

-- 3. Record the hold. A replayed key or a second hold for the same buyer changes nothing.
INSERT INTO holds (id, event_id, buyer_id, qty, expires_at)
VALUES (p_hold, p_event, p_buyer, p_qty, clock_timestamp() + p_ttl)
ON CONFLICT DO NOTHING;

-- 4. Mark the locked seats.
UPDATE tickets SET status = 'held', hold_id = p_hold
 WHERE event_id = p_event AND seq = ANY (seats);
```

Why each piece is there:

- **`SKIP LOCKED`** means a claimer never waits for a row. Postgres documents it for exactly this
  use, "multiple consumers accessing a queue-like table", and warns that it gives "an inconsistent
  view of the data" [1]. The inconsistency here is that a claimer can see nothing free while
  another transaction holds locks it is about to release. That errs towards "sold out", and the
  gate re-checks four times a second (section 5.4).
- **Random start** keeps claimers out of each other's way. It is the difference between
  2,997 and 19,004 claims per second at 256 connections.
- **Lock first, write second.** A request that cannot be filled writes nothing, so there is no
  compensating update to get wrong. It also keeps the statement's meaning independent of the query
  plan (section 9.5).
- **All or nothing.** A buyer asking for four tickets gets four or none.
- **One short transaction, committed at once.** The row lock is never held across the payment call.
- **`ORDER BY seq` through the partial index.** Without it the planner chose a sequential scan,
  which slowed as claimed rows built up at the front of the table.

The function returns one of five outcomes, and the service maps them to status codes:

| Outcome | Meaning | HTTP |
|---|---|---|
| `held` | The seats are yours until `expires_at` | 201 |
| `replayed` | This key was already used. Here is what it got | 200 |
| `sold_out` | No free ticket could be locked | 410, do not retry |
| `short` | Tickets remain, but fewer than you asked for | 409 |
| `buyer_limit` | You already hold tickets for this event | 409 |

### 5.4 The gate

Each app server does three things before it talks to the database
([`bench/flashd/src/main.rs`](bench/flashd/src/main.rs), about 200 lines):

1. **Sold-out flag.** When the ledger answers `sold_out`, the server refuses every request from
   memory for the next 250 ms. After that, one request is let through as a probe. If stock has come
   back because holds expired, the probe finds it and the sale resumes without anything having to
   notify the server. Only `sold_out` sets the flag. A buyer who asks for more than is left, or who
   already holds tickets, gets a 409 and the sale carries on. Otherwise one such request could
   pause the sale for everyone.
2. **Bounded admission.** At most 64 requests may be waiting for, or using, a database connection.
   Request 65 gets `503` with `Retry-After` straight away. This is what stops a queue from forming
   inside the server.
3. **A small, pre-warmed pool.** 32 connections, opened and prepared before the sale. On the test machine 32 and 64 connections performed alike and 16 was clearly slower at the highest load (`RESULTS.md`, section 3), so the size is something to find by test, at roughly two to four connections per core.

With several app servers, the limit that matters is the total at the database, so either divide the
pool between servers or put a pooler with a hard cap in front of Postgres. The random-start claim
tolerates being over-connected (19,004 claims per second at 256 connections), so a
mis-sized pool costs speed, not correctness.

### 5.5 What the client is told

| Status | Meaning | Client behaviour |
|---|---|---|
| 201 | Hold created; body has seats and `expires_at` | Go to payment |
| 200 | Same key seen before; same answer | Go to payment |
| 409 | Buyer limit, or fewer tickets left than requested | Show the reason; may ask for fewer |
| 410 | Sold out | Stop. Do not retry |
| 503 + `Retry-After` | Busy | Retry with the same key after a jittered delay, at most three times |

The retry rule matters as much as the status codes. Retries are the usual reason an overloaded
system stays overloaded after the cause has gone [9]. A terminal "sold out" and a capped, jittered
"busy" keep the stampede from feeding itself. Reusing the key on retry is what makes the retry safe.

## 6. Admission and fairness

Reasoning only; nothing in this section was built or measured.

The best-documented failure of a ticket sale was a failure of admission, not of inventory. In
Ticketmaster's November 2022 presale the number of invited fans matched supply, but traffic reached
3.5 billion requests, four times the previous peak, and carts were lost to validation errors in the
access-code system [6]. Nothing was oversold. Two rules follow.

- **Admission is checked offline.** The waiting room hands each buyer a signed token carrying the
  buyer id and an expiry. App servers verify the signature locally. There is no shared admission
  service to flood during the sale.
- **Admitted does not mean entitled.** The waiting room should over-admit on purpose, perhaps
  12,000 to 15,000 buyers for 10,000 tickets, because some will abandon. The gate turns away the
  surplus cheaply. The ledger alone decides who holds a ticket.

Fairness is a policy choice, and the document should make it instead of inheriting it. For a sale
that opens at a fixed time I would collect early arrivals in a pre-queue, shuffle it at the opening
moment, and serve later arrivals first-in-first-out. Strict first-in-first-out rewards whoever
connects fastest, which favours automation; Cloudflare and Queue-it both document the shuffled
pre-queue for this reason [7]. In a three-second sale the admission order is the outcome, so this
choice matters more than any tuning in section 5.

The per-buyer unique index is the architectural part of bot defence: one account cannot take more
than one hold, whatever the client does. Everything else (account verification, challenge pages)
sits in the waiting room and is outside this document.

## 7. Hold and payment lifecycle

```mermaid
stateDiagram-v2
  [*] --> held: claim() commits
  held --> confirmed: confirm_hold() wins, expires_at still in the future
  held --> expired: expire_holds() wins, expires_at has passed
  confirmed --> [*]: payment captured, tickets issued
  expired --> [*]: tickets back on sale
```

**The hold row is the state machine.** Confirming and expiring are each a single conditional update
on that one row, judged by the database's clock:

```sql
UPDATE holds SET status = 'confirmed'
 WHERE id = $1 AND status = 'held' AND expires_at > clock_timestamp();   -- confirm_hold()
UPDATE holds SET status = 'expired'
 WHERE status = 'held' AND expires_at <= clock_timestamp();              -- expire_holds()
```

Both take the same row lock, so one of them changes the row and the other finds `status` no longer
`'held'` and does nothing. The tickets are updated in the same transaction as whichever won. My
first draft confirmed ticket by ticket and let a claim take over expired tickets directly; under
test, a four-ticket hold could end up half confirmed and half sold to someone else (section 9.5).

**Expiry is a janitor, not a judge.** `expire_holds()` runs every second or so and puts lapsed
tickets back on sale. If it stops, nothing is oversold and no expired hold can be confirmed; stock
just returns late. The sold-out probe in the gate picks the tickets up when they return.

**Payment is authorised before the hold is confirmed, and captured after.**

```mermaid
sequenceDiagram
  participant B as Buyer
  participant S as App server
  participant L as Ledger
  participant P as Payment provider
  B->>S: POST /events/1/holds with Idempotency-Key
  S->>L: claim()
  L-->>S: held, seats, expires_at
  S-->>B: 201 hold
  B->>P: pay, authorise only
  P-->>S: authorised (webhook, at least once)
  S->>L: confirm_hold()
  alt hold still live
    L-->>S: true
    S->>P: capture, idempotency key = hold id
    S-->>B: tickets
  else hold expired
    L-->>S: false
    S->>P: cancel the authorisation, no charge
    S-->>B: hold expired, nothing charged
  end
```

- The hold lasts five minutes. When the buyer starts paying, it is extended once, to a hard cap of
  ten minutes from creation, so a slow card challenge does not lose the tickets.
- A payment that arrives after its hold has expired is the case every such system must face,
  because the hold timer and the payment are independent clocks. With authorise-then-capture the
  repair is to cancel an authorisation, which costs nothing, instead of refunding a charge.
- Stripe's hosted Checkout cannot expire a session in under 30 minutes [5], so a five-minute hold
  needs either its own timer calling the expire endpoint or a direct authorise-and-capture flow.
- Webhooks arrive at least once and in any order. `confirm_hold()` is safe to call twice: the second
  call finds the hold already confirmed. The capture carries the hold id as its idempotency key.
- If capture fails after the hold was confirmed, the tickets are released by an explicit,
  audited compensation. That path is rare, undersells if it goes wrong, and is not built here.
- Emails and ticket issue leave through an outbox table written in the same transaction as the
  confirmation, so they cannot be lost and cannot be sent for a sale that rolled back.

## 8. Correctness

### 8.1 Invariants

| # | Invariant | Enforced by |
|---|---|---|
| I1 | A ticket belongs to at most one live hold, and tickets sold never exceed capacity | One `hold_id` per ticket row; capacity is the row count |
| I2 | The gate may refuse a buyer when stock exists. It never grants one | The gate has no way to write a hold |
| I3 | One hold per idempotency key, one live hold per buyer, one capture per hold | Primary key; partial unique index; provider idempotency key |
| I4 | A hold reaches exactly one of `confirmed` or `expired` | One conditional update on the hold row |
| I5 | Every captured payment maps to a confirmed hold | Capture happens only after `confirm_hold()` returns true |
| I6 | Every hold reaches a final state within its lifetime plus one janitor interval | `expire_holds()` |
| I7 | A hold the buyer was told about survives a crash | `synchronous_commit = on` |

The `ledger_audit` view in the schema turns I1, I3 and I4 into one query whose bad columns must all
be zero. Every benchmark run ends with it.

### 8.2 Failure modes

| Failure | Without care it causes | What happens here |
|---|---|---|
| Two buyers race for the last ticket | Oversell | One locks the row; the other skips it and is told sold out |
| Client retries or double-submits | Two holds for one buyer | Same key collides on the primary key; `replayed` |
| App server dies mid-request | Lost or half-written sale | The claim is one transaction: it committed or it did not. The client retries with the same key |
| Database process crashes | Acknowledged sales lost | Durable commit. Measured: 0 lost of 111,612 acknowledged (section 9.4) |
| Database machine lost | Acknowledged sales lost; outage | Synchronous standby keeps the holds. The sale pauses for the failover: three seconds is shorter than any failover. Not measured |
| Confirm races expiry | Ticket both sold and released | One conditional update on the hold row decides |
| Payment lands after expiry | Charged with no ticket | Authorisation is cancelled, or the hold is re-claimed if stock remains |
| Duplicate or reordered webhook | Double confirm, double charge | `confirm_hold()` and capture are both idempotent on the hold id |
| Janitor stops | Stock never returns | Undersell only. Alert on holds past their expiry |
| Retry storm | Overload that sustains itself | Terminal 410, capped and jittered 503, bounded admission |
| Too many connections | Slow sale | Bounded pool. Random-start claim degrades gently (section 4.1) |
| Forgotten long transaction | Slow sale | Random-start claim kept 100% of its rate; lowest-seat kept 30% (section 9.4). Long transactions are still banned on the sale database |
| Wrong capacity loaded | Oversell of the venue | Capacity is the ticket row count, checked against the contract before the sale (section 11) |
| App server clock wrong | Early open, wrong expiry | Only the database clock is used for expiry |

The last-but-one row deserves weight. The oversells I could find reports of were loaded-capacity
mistakes, not races, though I saw those reports only as news summaries. A design can be perfectly
race-free and still sell a venue twice if the wrong number is loaded.

## 9. What was measured

Full tables, method and limits are in [`RESULTS.md`](RESULTS.md). All of it ran on one machine:
Ryzen 7 3700X (8 cores, 16 threads), 30 GB RAM, a consumer NVMe SSD measuring 832 µs per
flush, Postgres 19.0, durable commit. The load generator, the service and the database shared those
16 threads, and the machine was also running a 4-core virtual machine and a desktop session.
Treat the figures as lower bounds for this hardware.

### 9.1 The ledger alone: selling 10,000 tickets

N database connections each claim one ticket as fast as they can. Time is from the first to the
last winning commit. Median of the runs, with the range.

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

### 9.2 The whole path over HTTP

A load generator sending to the Rust service on loopback, every request a new buyer wanting one
ticket. With a target rate, latency is measured from the time each request was due to be sent.

| Offered req/s | Got through | Runs | p50 | p99 | Sold out in, median (range) | Sold each run |
|---|---|---|---|---|---|---|
| 50,000 | 49,942 | 1 | 0.4 ms | 6.2 ms | 0.76 s | 10,000 |
| 100,000 | 99,871 to 99,877 | 3 | 0.7 ms | 8.6 to 9.9 ms | 1.02 s (0.99 s to 1.21 s) | 10,000 |
| unthrottled | 254,310 to 255,586 | 3 | 1.8 ms | 6.0 ms | 1.43 s (1.38 s to 1.52 s) | 10,000 |

### 9.3 What the gate is for

Same machine, same 100,000 requests per second offered, with parts of the design removed.

| Design | Got through, req/s | Median latency | p99 latency | Sold out in |
|---|---|---|---|---|
| **Gate + ticket rows** (the design) | 99,877 | 0.7 ms | 8.6 ms | 1.02 s |
| No gate, ticket rows | 14,839 | 4.11 s | 6.81 s | 0.58 s |
| Gate + counter row | 99,942 | 0.6 ms | 3.8 ms | 6.25 s |
| No gate, counter row | 15,042 | 7.93 s | 10.17 s | 5.97 s |

The gate without the ticket-row ledger stays responsive and takes far too long to sell out. The
ticket-row ledger without the gate sells out quickly and leaves everyone else waiting seconds for an
answer. Neither half is enough alone.

### 9.4 Faults

- **Hard crash.** Every database process killed with `kill -9` during a sale, five times. With
  durable commit: 0 of 111,612 acknowledged holds lost. With
  `synchronous_commit = off`, which is the usual way to make a single counter row fast enough:
  705 and 27 acknowledged holds lost. No run left a hold with the wrong tickets.
- **A long transaction left open.** One idle `REPEATABLE READ` session for 20 seconds. The
  random-start claim kept 100% of its rate, the lowest-seat claim 30%,
  64 buckets 73%.
- **Replay storm.** 156,490 requests drawn from 3,000 idempotency keys: 3,000 holds, audit clean.
- **Confirm racing expiry.** 25 ms holds confirmed at a random moment either side of expiry, with
  the janitor running every 2 ms: 26,655 holds, 11,948 confirmed and
  14,707 expired, audit clean.

### 9.5 What testing changed

Two parts of my first draft were wrong. I am listing them because the fixes are the design.

1. **Lowest free seat first.** It read naturally and it met the target at 32 connections. At 256
   it managed 2,997 claims per second and took 2.64 s to sell out.
   Random start replaced it.
2. **Expiry folded into the claim, confirm written per ticket.** It saved a background job. Under a
   race test it left 12 holds partly confirmed out of 27,612. The hold row
   became the single place where confirm and expire are decided.

Two smaller ones. The common one-statement form, `UPDATE ... WHERE seq IN (SELECT ... LIMIT n FOR
UPDATE SKIP LOCKED)`, never took more than `n` rows in my tests, but when I forced the planner into
a nested-loop plan every statement ran past a three-second timeout. Locking first and updating by
key afterwards removes the dependence on the plan. And the first HTTP runs showed a one-second
latency tail that turned out to be connections retrying their handshake against a full accept
queue at the instant the sale opened; a deeper queue removed it.

### 9.6 What was not measured

- More than one machine, and arrival rates beyond what one machine could generate.
- Replication, failover and loss of power. The crash test kills processes; it does not cut power.
- The waiting room, fairness and payment.
- Server-grade storage. A drive with a 20 to 50 µs flush would raise every durable figure here.
- A formal model of the hold protocol, and property-based tests. Both are worth doing before this
  carried real money.

## 10. Growth and variants

- **More app servers.** Each has its own flag and admission bound, so the reject path scales by
  adding servers. Each learns "sold out" from its own first empty claim, which costs one database
  round trip per server per 250 ms. Cap total database connections as in section 5.4.
- **A shared gate in Redis (option B).** Worth adding when the sum of every server's admission
  bound would admit far more than the ledger can serve. Rules: seed the counter with no more than
  the ledger's free stock; treat a missing key as zero, so an empty Redis refuses everything;
  rebuild it from the ledger with the gate closed, never from a replica; never let it write a hold.
  On one server it adds nothing: the in-memory gate already handled 254,310 to 255,586 requests per
  second, against 67,700 to 78,407 calls per second for Redis here.
- **Far larger inventory.** Ticket rows partition naturally by event. If the claim rate itself must
  rise, bucket counters were faster here (25,747 claims per second) at the cost of
  reconciliation, and Shopify's variant keeps only a bounded pool of available rows per item [4].
- **Assigned seats.** The same table with section, row and number columns. Choosing specific seats
  is `WHERE seq = ANY($seats) AND status = 'available' FOR UPDATE SKIP LOCKED`; fewer rows back
  than asked means "just taken". Best-available search is a separate problem and not covered.
- **Faster storage.** The flush time sets the ceiling of everything in section 4.1.
- **Several regions.** The ledger has one writing region. The edge and the gate reject worldwide;
  only admitted requests cross to the ledger's region.

## 11. Running the sale

- Load tickets, then check `ledger_audit` and compare the ticket row count with the contracted
  capacity. Two people sign that number off.
- `ANALYZE` the tables and run a `CHECKPOINT` shortly before opening.
- Open and prepare every pooled connection before opening. Never during.
- No other workload on the sale database. Set `idle_in_transaction_session_timeout`; point
  reporting at a replica.
- `synchronous_commit` stays on. It is the difference between zero and a hundred lost sales.
- Have a pause switch that makes every app server answer 503, for a failover or a wrong capacity.
- Watch: tickets held against capacity, time since first hold, admissions refused by reason,
  claim latency, pool wait, holds past expiry, and the audit view.
- Rehearse with the scripts in `bench/` on the production hardware. The numbers in this document
  describe my desktop.

## 12. Open questions

- What is the real arrival profile? Everything above assumes 100,000 to 1,000,000 per second.
- Is a synchronous standby's extra round trip per commit affordable? I expect so, since the claim
  path shares each flush across many claims, but I have not measured it.
- Should the last few tickets be offered to buyers who asked for more than remained?
- How long should a hold last for payment methods that cannot authorise and capture separately?

## How this was produced

I used an AI coding assistant for the literature search, for writing the benchmark code, and for
drafting. Every number in this document was measured on my own hardware by the scripts in `bench/`,
and the two design changes in section 9.5 came out of those runs. Sources marked ✓ below were
re-fetched and checked against the quoted text on 11 December 2026; the others were read during
research and not re-checked.

## References

1. ✓ PostgreSQL documentation, SELECT, "The Locking Clause". https://www.postgresql.org/docs/current/sql-select.html
2. ✓ PostgreSQL documentation, Transaction Isolation, "Read Committed Isolation Level". https://www.postgresql.org/docs/current/transaction-iso.html
3. ✓ Redis documentation, Replication. https://redis.io/docs/latest/operate/oss_and_stack/management/replication/
4. ✓ Shopify Engineering, "Scaling inventory reservations", 12 May 2026. https://shopify.engineering/scaling-inventory-reservations
5. ✓ Stripe documentation, "Manage limited inventory with Checkout". https://docs.stripe.com/payments/checkout/managing-limited-inventory
6. Ticketmaster, "Taylor Swift | The Eras Tour onsale explained", November 2022. https://business.ticketmaster.com/press-release/taylor-swift-the-eras-tour-onsale-explained/
7. Cloudflare, "Building Waiting Room on Workers and Durable Objects". https://blog.cloudflare.com/building-waiting-room-on-workers-and-durable-objects ; Queue-it, "First-in-first-out vs randomization". https://www.queue-it.com/blog/first-in-first-out-randomization
8. ✓ Ants Aasma, "Fixing lock contention in OLTP", Nordic PGDay 2026 (slides). https://www.postgresql.eu/events/nordicpgday2026/sessions/session/7416/slides/830/fixing-locks.pdf
9. Huang et al., "Metastable Failures in the Wild", OSDI 2022. https://www.usenix.org/system/files/osdi22-huang-lexiang.pdf ; Google SRE Book, "Handling Overload". https://sre.google/sre-book/handling-overload/
