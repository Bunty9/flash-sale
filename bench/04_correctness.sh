#!/usr/bin/env bash
# Correctness under concurrency. Every check is a query on the ledger.
set -uo pipefail; . "$(dirname "$0")/lib.sh"
OUT="$RES/04_correctness.txt"; : > "$OUT"
say() { echo "$*" | tee -a "$OUT"; }
q() { psql -AXqt -F ' ' -c "$1" | sed 's/^/   /' | tee -a "$OUT"; }
audit() { psql -AXqx -c "SELECT * FROM ledger_audit" | tr '\n' ' ' | sed 's/^/   ledger_audit: /; s/|/=/g; s/$/\n/' | tee -a "$OUT"; }

say "C1  UPDATE .. WHERE seq IN (SELECT .. LIMIT 3 FOR UPDATE SKIP LOCKED): can one statement take more than 3 rows?"
for plan in "default" "-c enable_nestloop=off" "-c enable_indexscan=off -c enable_bitmapscan=off" \
            "-c enable_hashjoin=off -c enable_mergejoin=off -c enable_hashagg=off -c enable_sort=off -c enable_material=off -c enable_memoize=off"; do
  seed 20000 >/dev/null
  opt="$plan"; [ "$plan" = default ] && opt=""
  PGOPTIONS="$opt -c statement_timeout=3000" timeout 30 pgbench -n -f "$PGB/in_subquery.sql" -c 16 -j 8 -T 4 > "$RES/raw/c1.out" 2>&1
  psql -qXAtc "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'pgbench'" >/dev/null; sleep 0.5
  say "  planner: $plan"
  q "SELECT 'statements=' || count(*) || ' max_rows_per_statement=' || coalesce(max(n), 0) || ' statements_over_3=' || count(*) FILTER (WHERE n > 3) || ' clients_hit_3s_timeout=$(grep -c 'statement timeout' "$RES/raw/c1.out")' FROM (SELECT count(*) n FROM tickets WHERE hold_id IS NOT NULL GROUP BY hold_id) x"
done

say "C2  replay storm: 64 clients drawing from 3,000 idempotency keys, 10,000 tickets"
seed 10000 >/dev/null
pgbench -n -M prepared -f "$PGB/replay.sql" -c 64 -j 8 -T 6 > "$RES/raw/c2.out" 2>&1
say "   requests=$(awk '/actually processed/{print $NF}' "$RES/raw/c2.out")"
q "SELECT 'holds=' || count(*) || ' distinct_keys=' || count(DISTINCT id) || ' sum_qty=' || sum(qty) FROM holds"
audit

say "C3a confirm races expiry, FIRST DRAFT lifecycle (expiry inside the claim, confirm per ticket): 25 ms holds, 48 clients, 400 seats"
seed 400 >/dev/null
pgbench -n -f "$PGB/race_draft.sql" -c 48 -j 8 -T 15 > "$RES/raw/c3a.out" 2>&1
q "SELECT 'holds=' || count(*) || ' fully_confirmed=' || count(*) FILTER (WHERE confirmed_rows = qty) || ' not_confirmed=' || count(*) FILTER (WHERE confirmed_rows = 0) || ' PARTLY_CONFIRMED=' || count(*) FILTER (WHERE confirmed_rows BETWEEN 1 AND qty - 1) FROM draft_log"

say "C3b confirm races expiry, FINAL lifecycle (compare-and-set on the hold row, janitor every 2 ms): 25 ms holds, 48 clients, 60,000 seats"
seed 60000 >/dev/null
pgbench -n -f "$PGB/race_final.sql@24" -f "$PGB/janitor.sql@1" -c 48 -j 8 -T 15 > "$RES/raw/c3b.out" 2>&1
sleep 0.2; psql -qXAtc "SELECT expire_holds(1000000)" >/dev/null
q "SELECT 'holds=' || count(*) || ' confirmed=' || count(*) FILTER (WHERE status = 'confirmed') || ' expired=' || count(*) FILTER (WHERE status = 'expired') || ' still_held=' || count(*) FILTER (WHERE status = 'held') FROM holds"
q "SELECT 'expired_holds_still_owning_tickets=' || count(*) FROM holds h WHERE status = 'expired' AND EXISTS (SELECT 1 FROM tickets t WHERE t.hold_id = h.id)"
audit
