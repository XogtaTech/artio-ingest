-- What the qualification's transformation steps read from the source
-- (qualification/transform.sh): 500,000 orders of the customers that seed.sql
-- makes, their shipments, and three days of a customer register.
--
-- Some orders are wrong on purpose, each in one way, and some name a customer
-- that does not exist. How many of each is not written here: the exercise asks
-- this database, and compares.
DROP TABLE IF EXISTS orders;
CREATE TABLE orders (
    order_id     bigint PRIMARY KEY,
    customer_id  bigint,
    order_date   date          NOT NULL,
    status       text          NOT NULL,
    amount       numeric(11,2) NOT NULL,
    discount     numeric(5,4)  NOT NULL
);
INSERT INTO orders
SELECT
    i,
    CASE WHEN i % 997 = 0 THEN NULL            -- no customer
         WHEN i % 499 = 0 THEN 900000 + i      -- a customer nobody has
         ELSE 1 + (i * 7919) % 3000 END,
    date '2026-09-01' + (i % 30)::int,
    CASE WHEN i % 1009 = 0 THEN 'unknown'      -- no status there is
         WHEN i % 5 = 0 THEN 'open'
         WHEN i % 7 = 0 THEN 'Cancelled'
         ELSE 'Settled' END,
    CASE WHEN i % 1013 = 0 THEN -1.00          -- less than nothing
         ELSE ((i * 104729) % 9999999)::numeric / 100 + 0.01 END,
    ((i % 2500)::numeric) / 10000
FROM generate_series(1::bigint, 500000) AS i;

-- One shipment an order, but for every eighth, which has not left yet; and two
-- million of orders that are not in the table above, so that this one does not
-- fit the memory the exercise allows.
DROP TABLE IF EXISTS shipments;
CREATE TABLE shipments (
    order_id     bigint PRIMARY KEY,
    carrier      text      NOT NULL,
    weight_kg    numeric(9,3) NOT NULL,
    shipped_at   timestamp NOT NULL
);
INSERT INTO shipments
SELECT i, 'carrier ' || i % 9, ((i * 31) % 99999)::numeric / 1000,
    timestamp '2026-09-02 06:30:00' + i * interval '1 second'
FROM generate_series(1::bigint, 2500000) AS i
WHERE i % 8 <> 0;

-- The register as it is exported each day: everybody, whether they changed or
-- not. Who is missing has left, and some of them come back.
DROP TABLE IF EXISTS register;
CREATE TABLE register (
    day          int       NOT NULL,
    customer_id  bigint    NOT NULL,
    segment      text      NOT NULL,
    city         text,
    credit       numeric(11,2) NOT NULL,
    reviewed_on  date      NOT NULL,
    visits       int       NOT NULL,           -- changes every day, and is not followed
    changed_at   timestamp NOT NULL,
    PRIMARY KEY (day, customer_id)
);
INSERT INTO register
SELECT d, i,
    CASE WHEN i % 11 = 0 THEN 'day ' || d ELSE 'retail' END,                       -- changes every day
    CASE WHEN i % 13 = 0 AND d = 2 THEN NULL WHEN i % 17 = 0 AND d = 3 THEN 'Nice' ELSE 'Lyon' END,
    (i % 5000)::numeric + CASE WHEN i % 19 = 0 AND d >= 2 THEN 0.01 ELSE 0 END,     -- one cent more from day 2
    date '2026-08-31' + CASE WHEN i % 23 = 0 AND d = 3 THEN 1 ELSE 0 END,            -- one day later on day 3
    d * 10 + (i % 7)::int,
    timestamp '2026-09-01 08:00:00' + (d - 1) * interval '1 day' + i * interval '1 millisecond'
FROM generate_series(1, 3) AS d, generate_series(1, 20000) AS i
WHERE NOT (i % 101 = 0 AND d = 2)                                                  -- gone on day 2, back on day 3
  AND NOT (i % 103 = 0 AND d >= 2)                                                 -- gone for good
  AND NOT (i % 107 = 0 AND d = 1);                                                 -- new on day 2
