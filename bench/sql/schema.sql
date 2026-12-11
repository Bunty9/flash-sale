-- Flash-sale ledger: the design. Postgres is the only authority on who holds which ticket.
--
-- Deliberately no foreign keys onto events or holds. A foreign-key check takes a KEY SHARE lock on
-- the parent row; pointing every claim at the one event row would rebuild the shared hot spot this
-- design exists to avoid. ledger_audit (bottom of this file) checks the same relationships instead.

CREATE TABLE events (
  id int PRIMARY KEY,
  capacity int NOT NULL CHECK (capacity > 0)
);

-- A hold is a buyer's claim on tickets. Its id IS the client's idempotency key, so a retried
-- request collides on the primary key and gets the first answer back.
-- The hold row is the state machine: confirm and expire are each one compare-and-set on status.
CREATE TABLE holds (
  id uuid PRIMARY KEY,
  event_id int NOT NULL,
  buyer_id bigint NOT NULL,
  qty smallint NOT NULL CHECK (qty BETWEEN 1 AND 8),
  status text NOT NULL DEFAULT 'held' CHECK (status IN ('held', 'confirmed', 'expired')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- Per-buyer limit, enforced by the database: one live hold per buyer per event.
CREATE UNIQUE INDEX holds_one_live_per_buyer ON holds (event_id, buyer_id) WHERE status IN ('held', 'confirmed');
CREATE INDEX holds_expiring ON holds (expires_at) WHERE status = 'held';

-- One row per sellable ticket. A row carries at most one hold_id, so a ticket cannot be sold twice.
CREATE TABLE tickets (
  event_id int NOT NULL,
  seq int NOT NULL,
  status text NOT NULL DEFAULT 'available' CHECK (status IN ('available', 'held', 'confirmed')),
  hold_id uuid,
  PRIMARY KEY (event_id, seq)
);
CREATE INDEX tickets_available ON tickets (event_id, seq) WHERE status = 'available';
CREATE INDEX tickets_by_hold ON tickets (hold_id) WHERE hold_id IS NOT NULL;

-- claim: take p_qty tickets or none.
--   held         seats are yours until expires_at
--   replayed     this key was already used; seats are what it got (empty if that hold has lapsed)
--   sold_out     no free ticket could be locked
--   short        some tickets are free, but fewer than p_qty
--   buyer_limit  this buyer already has a live hold under another key
-- Lock first, write second: a request that cannot be filled writes nothing.
CREATE FUNCTION claim(p_event int, p_hold uuid, p_buyer bigint, p_qty int,
                      p_ttl interval DEFAULT '5 minutes',
                      OUT outcome text, OUT seats int[])
LANGUAGE plpgsql AS $$
DECLARE r int; more int[];
BEGIN
  -- Start at a random seat and wrap once. If every claimer started at the lowest free seat they
  -- would all walk the same locked rows; measured, that falls below target past 32 connections.
  SELECT 1 + floor(random() * capacity)::int INTO r FROM events WHERE id = p_event;
  SELECT array_agg(seq) INTO seats FROM (
    SELECT seq FROM tickets
     WHERE event_id = p_event AND status = 'available' AND seq >= r
     ORDER BY seq LIMIT p_qty FOR UPDATE SKIP LOCKED) s;
  seats := coalesce(seats, '{}');
  IF cardinality(seats) < p_qty THEN
    SELECT array_agg(seq) INTO more FROM (
      SELECT seq FROM tickets
       WHERE event_id = p_event AND status = 'available' AND seq < r
       ORDER BY seq LIMIT p_qty - cardinality(seats) FOR UPDATE SKIP LOCKED) s;
    seats := seats || coalesce(more, '{}');
  END IF;

  IF cardinality(seats) < p_qty THEN
    IF EXISTS (SELECT 1 FROM holds WHERE id = p_hold) THEN
      outcome := 'replayed';
      seats := coalesce((SELECT array_agg(seq ORDER BY seq) FROM tickets WHERE hold_id = p_hold), '{}');
    ELSE
      outcome := CASE WHEN cardinality(seats) = 0 THEN 'sold_out' ELSE 'short' END;
      seats := '{}';  -- the row locks drop at commit; nothing was written
    END IF;
    RETURN;
  END IF;

  INSERT INTO holds (id, event_id, buyer_id, qty, expires_at)
  VALUES (p_hold, p_event, p_buyer, p_qty, clock_timestamp() + p_ttl)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    IF EXISTS (SELECT 1 FROM holds WHERE id = p_hold) THEN
      outcome := 'replayed';
      seats := coalesce((SELECT array_agg(seq ORDER BY seq) FROM tickets WHERE hold_id = p_hold), '{}');
    ELSE
      outcome := 'buyer_limit';
      seats := '{}';
    END IF;
    RETURN;
  END IF;

  UPDATE tickets SET status = 'held', hold_id = p_hold WHERE event_id = p_event AND seq = ANY (seats);
  outcome := 'held';
END $$;

-- confirm: called once payment is authorised. Wins only while the hold is still live, by the
-- database clock. Racing expire_holds, exactly one of the two changes the row.
CREATE FUNCTION confirm_hold(p_hold uuid) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  UPDATE holds SET status = 'confirmed'
   WHERE id = p_hold AND status = 'held' AND expires_at > clock_timestamp();
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE tickets SET status = 'confirmed' WHERE hold_id = p_hold;
  RETURN true;
END $$;

-- expire: the janitor. Puts the tickets of lapsed holds back on sale.
-- Nothing oversells if it never runs; stock just comes back later.
CREATE FUNCTION expire_holds(p_limit int DEFAULT 500) RETURNS int LANGUAGE plpgsql AS $$
DECLARE ids uuid[]; n int;
BEGIN
  WITH e AS (
    UPDATE holds SET status = 'expired'
     WHERE id IN (SELECT id FROM holds
                   WHERE status = 'held' AND expires_at <= clock_timestamp()
                   LIMIT p_limit FOR UPDATE SKIP LOCKED)
       AND status = 'held' AND expires_at <= clock_timestamp()
    RETURNING id)
  SELECT array_agg(id) INTO ids FROM e;
  IF ids IS NULL THEN RETURN 0; END IF;
  UPDATE tickets SET status = 'available', hold_id = NULL WHERE hold_id = ANY (ids);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

CREATE PROCEDURE seed_event(p_event int, p_capacity int) LANGUAGE sql AS $$
  INSERT INTO events VALUES (p_event, p_capacity);
  INSERT INTO tickets (event_id, seq) SELECT p_event, g FROM generate_series(1, p_capacity) g;
$$;

-- One row. tickets_taken must equal seats_in_live_holds; every other column must be 0.
CREATE VIEW ledger_audit AS
SELECT
  (SELECT count(*) FROM tickets WHERE status <> 'available') AS tickets_taken,
  (SELECT coalesce(sum(qty), 0) FROM holds WHERE status IN ('held', 'confirmed')) AS seats_in_live_holds,
  (SELECT count(*) FROM holds h WHERE status IN ('held', 'confirmed')
      AND qty <> (SELECT count(*) FROM tickets t WHERE t.hold_id = h.id)) AS holds_with_wrong_ticket_count,
  (SELECT count(*) FROM tickets t WHERE status <> 'available'
      AND NOT EXISTS (SELECT 1 FROM holds h WHERE h.id = t.hold_id AND h.status IN ('held', 'confirmed'))) AS tickets_without_live_hold,
  (SELECT count(*) FROM tickets t JOIN holds h ON h.id = t.hold_id
    WHERE (t.status = 'confirmed') <> (h.status = 'confirmed')) AS ticket_hold_status_mismatch,
  (SELECT count(*) FROM events e
    WHERE capacity <> (SELECT count(*) FROM tickets t WHERE t.event_id = e.id)) AS events_with_wrong_ticket_rows;
