\set k random(1, 3000)
\set qty (:k % 4) + 1
SELECT outcome FROM claim(1, md5(:k::text)::uuid, :k, :qty);
