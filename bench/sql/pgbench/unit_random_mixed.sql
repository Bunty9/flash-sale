\set buyer random(1, 100000000000000)
\set qty random(1, 4)
SELECT outcome FROM claim(1, gen_random_uuid(), :buyer, :qty);
