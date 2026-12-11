\set buyer random(1, 100000000000000)
SELECT outcome FROM claim(1, gen_random_uuid(), :buyer, 1);
