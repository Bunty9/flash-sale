\set buyer random(1, 100000000000000)
SELECT claim_bucket(1, gen_random_uuid(), :buyer, 1);
