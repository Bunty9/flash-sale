-- Everything the design was compared against. None of this is part of the design.

-- (a) One counter row per event: the "hot row".
CREATE TABLE counter (event_id int PRIMARY KEY, remaining int NOT NULL CHECK (remaining >= 0));

-- Best case for the counter: the contended row is locked last, so the lock is held only for the commit.
CREATE FUNCTION claim_counter(p_event int, p_hold uuid, p_buyer bigint, p_qty int) RETURNS boolean
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO holds (id, event_id, buyer_id, qty, expires_at)
  VALUES (p_hold, p_event, p_buyer, p_qty, clock_timestamp() + interval '5 minutes')
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE counter SET remaining = remaining - p_qty WHERE event_id = p_event AND remaining >= p_qty;
  IF NOT FOUND THEN DELETE FROM holds WHERE id = p_hold; RETURN false; END IF;
  RETURN true;
END $$;

-- (b) The counter split into 64 rows.
CREATE TABLE buckets (
  event_id int NOT NULL, bucket int NOT NULL, remaining int NOT NULL CHECK (remaining >= 0),
  PRIMARY KEY (event_id, bucket));

CREATE FUNCTION claim_bucket(p_event int, p_hold uuid, p_buyer bigint, p_qty int) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE b int := floor(random() * 64)::int; i int;
BEGIN
  INSERT INTO holds (id, event_id, buyer_id, qty, expires_at)
  VALUES (p_hold, p_event, p_buyer, p_qty, clock_timestamp() + interval '5 minutes')
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN RETURN false; END IF;
  FOR i IN 0 .. 63 LOOP  -- probe from a random bucket; sold out only when every bucket refuses
    UPDATE buckets SET remaining = remaining - p_qty
     WHERE event_id = p_event AND bucket = (b + i) % 64 AND remaining >= p_qty;
    IF FOUND THEN RETURN true; END IF;
  END LOOP;
  DELETE FROM holds WHERE id = p_hold;
  RETURN false;
END $$;

-- (c) Ticket rows, but every claimer takes the lowest free seat. This was the first draft of claim().
CREATE FUNCTION claim_lowest(p_event int, p_hold uuid, p_buyer bigint, p_qty int) RETURNS int[]
LANGUAGE plpgsql AS $$
DECLARE got int[];
BEGIN
  SELECT array_agg(seq) INTO got FROM (
    SELECT seq FROM tickets WHERE event_id = p_event AND status = 'available'
     ORDER BY seq LIMIT p_qty FOR UPDATE SKIP LOCKED) s;
  IF coalesce(cardinality(got), 0) < p_qty THEN RETURN NULL; END IF;
  INSERT INTO holds (id, event_id, buyer_id, qty, expires_at)
  VALUES (p_hold, p_event, p_buyer, p_qty, clock_timestamp() + interval '5 minutes')
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  UPDATE tickets SET status = 'held', hold_id = p_hold WHERE event_id = p_event AND seq = ANY (got);
  RETURN got;
END $$;

-- (d) The first draft of the hold lifecycle: expiry folded into the claim, confirm written per ticket.
-- Kept only so 04_correctness.sh can show the race that made it unusable.
CREATE TABLE tickets_draft (seq int PRIMARY KEY, status text NOT NULL DEFAULT 'available', hold_id uuid, expires_at timestamptz);
CREATE INDEX ON tickets_draft (hold_id) WHERE hold_id IS NOT NULL;
CREATE TABLE draft_log (hold_id uuid, qty int, confirmed_rows int);

-- Reset everything and put p_tickets on sale in all three mechanisms.
CREATE PROCEDURE seed_bench(p_tickets int) LANGUAGE plpgsql AS $$
BEGIN
  TRUNCATE events, tickets, holds, counter, buckets, tickets_draft, draft_log;
  CALL seed_event(1, p_tickets);
  INSERT INTO counter VALUES (1, p_tickets);
  INSERT INTO buckets SELECT 1, g, p_tickets / 64 + (g < p_tickets % 64)::int FROM generate_series(0, 63) g;
  INSERT INTO tickets_draft (seq) SELECT g FROM generate_series(1, 400) g;
END $$;
