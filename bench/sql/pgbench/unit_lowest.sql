\set buyer random(1, 100000000000000)
SELECT claim_lowest(1, gen_random_uuid(), :buyer, 1);
