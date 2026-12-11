\set k random(1, 1000000000000000)
UPDATE tickets SET status = 'held', hold_id = md5(:k::text)::uuid WHERE event_id = 1 AND seq IN (SELECT seq FROM tickets WHERE event_id = 1 AND status = 'available' LIMIT 3 FOR UPDATE SKIP LOCKED);
