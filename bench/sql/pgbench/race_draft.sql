\set k random(1, 1000000000000000)
\set qty random(2, 4)
\set d random(15, 35)
UPDATE tickets_draft SET status = 'held', hold_id = md5(:k::text)::uuid, expires_at = now() + interval '25 milliseconds' WHERE seq IN (SELECT seq FROM tickets_draft WHERE status = 'available' OR (status = 'held' AND expires_at <= now()) ORDER BY seq LIMIT :qty FOR UPDATE SKIP LOCKED);
\sleep :d ms
WITH u AS (UPDATE tickets_draft SET status = 'confirmed' WHERE hold_id = md5(:k::text)::uuid AND status = 'held' AND expires_at > now() RETURNING 1) INSERT INTO draft_log SELECT md5(:k::text)::uuid, :qty, count(*) FROM u;
