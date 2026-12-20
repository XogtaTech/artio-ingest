-- What each CDP engine is asked about the tables write.sh committed. One row
-- per check, integers and plain labels only, so Spark SQL, Hive (beeline) and
-- Impala (impala-shell) print the same text and one expected file serves all
-- three. expected.tsv holds the answers; change both together.

-- accounts: 5 rows appended, then an upsert renamed id 2 and added id 6.
-- Columns: rows, sum(id), the upserted row, a UTF-8 name, an all-null row,
-- the int16 / int32 / double extremes, rows from the change batch (date),
-- rows with a timestamptz, total binary length.
SELECT 'accounts', count(*), sum(id),
  sum(CASE WHEN id = 2 AND name = 'Bob2' AND qty = 201 THEN 1 ELSE 0 END),
  sum(CASE WHEN id = 4 AND name = 'Zoë' AND branch = 20 THEN 1 ELSE 0 END),
  sum(CASE WHEN id = 3 AND name IS NULL AND branch IS NULL AND balance IS NULL THEN 1 ELSE 0 END),
  sum(CASE WHEN id = 5 AND branch = -32768 AND qty = 2147483647 AND balance = 1e300 THEN 1 ELSE 0 END),
  sum(CASE WHEN load_date = DATE '2026-12-19' THEN 1 ELSE 0 END),
  sum(CASE WHEN year(loaded_at) = 2026 THEN 1 ELSE 0 END),
  sum(length(photo))
FROM cdp.accounts;

-- daily: identity-partitioned on a date; 2026-12-18 was loaded twice with
-- snapshot semantics and must hold one load's rows.
SELECT 'daily', count(*), count(DISTINCT load_date), sum(id) FROM cdp.daily;
SELECT 'daily_1219', count(*) FROM cdp.daily WHERE load_date = DATE '2026-12-19';

-- mf_types: a copybook unload. Packed decimal(9,2), zoned and binary integers.
SELECT 'mf_types', count(*),
  CAST(sum(f_packed_s) * 100 AS BIGINT),
  sum(f_zoned_u), sum(f_zoned_s), sum(f_bin_h), sum(f_bin_d),
  sum(CASE WHEN f_text = 'ACME TOOLS' AND f_packed_s = 1234.56 THEN 1 ELSE 0 END)
FROM cdp.mf_types;

-- ints: TINYINT and the unsigned types. Rows, how many t are not null, the
-- sum of each column (each one row's extreme), the decimal(20,0) sum as a
-- BIGINT, and the row of maxima by value.
SELECT 'ints', count(*), count(t), sum(t), sum(ut), sum(us), sum(ui),
  CAST(sum(ubi) AS BIGINT),
  sum(CASE WHEN id = 2 AND t = 127 AND ut = 255 AND us = 65535 AND ui = 4294967295
    AND ubi = 9223372036854775807 THEN 1 ELSE 0 END)
FROM cdp.ints;

-- mf_groups: a copybook with nested groups, flattened to one column per leaf
-- and loaded in two batches whose files had the same name. Rows, sum(id),
-- sum of the doubly nested zip, the balances in cents, one row by two leaves.
SELECT 'mf_groups', count(*), sum(cust_id), sum(cust_addr_post_zip),
  CAST(sum(balance) * 100 AS BIGINT),
  sum(CASE WHEN cust_name_last_name = 'TURING' AND cust_addr_city = 'WILMSLOW' THEN 1 ELSE 0 END)
FROM cdp.mf_groups;
