-- The source table the qualification exercise reads.
--
-- Three days of rows with an ascending updated_at, because the profile's
-- incremental ingestion is driven by a watermark over that column: day one is
-- the full load, and each later day is the window since the destination's
-- watermark. Money is numeric(11,2) rather than a float, which is the whole
-- reason the engine has exact decimals — a qualification against float columns
-- would not exercise the claim.
--
-- email is here to be protected. It is the column the contract tokenizes, so
-- that "protection was applied" is a statement about a value in a table rather
-- than about a flag in a manifest.
DROP TABLE IF EXISTS customers;
CREATE TABLE customers (
    id          bigint PRIMARY KEY,
    name        text        NOT NULL,
    email       text        NOT NULL,
    amount      numeric(11,2) NOT NULL,
    updated_at  timestamp   NOT NULL
);

INSERT INTO customers (id, name, email, amount, updated_at)
SELECT
    i,
    'customer ' || lpad(i::text, 6, '0'),
    'user' || lpad(i::text, 6, '0') || '@example.com',
    -- Values that a float would round and a decimal will not, so the
    -- exact-numbers claim is under test rather than assumed.
    (i::numeric / 100) + 0.01,
    timestamp '2026-09-01 00:00:00' + ((i % 3) * interval '1 day') + (i * interval '1 second')
FROM generate_series(1, 3000) AS i;
