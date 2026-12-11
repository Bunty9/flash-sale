#!/usr/bin/env python
"""kill -9 Postgres mid-sale, then compare what clients were told against what the ledger kept.
usage: 05_crash.py on|off   (synchronous_commit)"""
import os, random, subprocess, sys, threading, time, uuid
import psycopg

sync = sys.argv[1]; bench = os.path.dirname(os.path.abspath(__file__))
dsn = f"host={os.environ['PGHOST']} port={os.environ['PGPORT']} dbname=flash options='-c synchronous_commit={sync}'"
acked, lock, stop = [], threading.Lock(), threading.Event()

def worker():
    mine = []
    try:
        with psycopg.connect(dsn, autocommit=True) as c:
            while not stop.is_set():
                h = uuid.uuid4()
                outcome = c.execute("SELECT outcome FROM claim(1, %s, %s, 1)", (h, random.getrandbits(48)), prepare=True).fetchone()[0]
                if outcome == "held":
                    mine.append(h)  # the server answered: this buyer was told they hold a ticket
    except psycopg.Error:
        pass
    with lock:
        acked.extend(mine)

subprocess.run(["psql", "-qXc", "CALL seed_bench(400000)", "-c", "CHECKPOINT"], check=True)
threads = [threading.Thread(target=worker) for _ in range(32)]
t0 = time.time(); [t.start() for t in threads]
time.sleep(4)
subprocess.run([f"{bench}/pg.sh", "kill9"]); ran = time.time() - t0
stop.set(); [t.join() for t in threads]
t1 = time.time(); subprocess.run([f"{bench}/pg.sh", "start"], check=True); recovery = time.time() - t1
with psycopg.connect(dsn) as c:
    found = c.execute("SELECT count(*) FROM holds WHERE id = ANY(%s)", (acked,)).fetchone()[0]
    ledger = c.execute("SELECT count(*) FROM holds").fetchone()[0]
    wrong = c.execute("SELECT holds_with_wrong_ticket_count + tickets_without_live_hold FROM ledger_audit").fetchone()[0]
print(f"{sync}\t{len(acked)}\t{len(acked) / ran:.0f}\t{found}\t{len(acked) - found}\t{ledger - found}\t{wrong}\t{recovery:.2f}")
