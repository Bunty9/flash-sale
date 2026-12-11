\set k random(1, 1000000000000000)
\set qty random(2, 4)
\set d random(15, 35)
SELECT outcome FROM claim(1, md5(:k::text)::uuid, :k, :qty, interval '25 milliseconds');
\sleep :d ms
SELECT confirm_hold(md5(:k::text)::uuid);
