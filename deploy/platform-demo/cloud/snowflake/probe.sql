-- The same twelve questions in all three accounts.
--
-- Nothing here is cloud-specific: identical database, schemas, table names and
-- SQL, so any difference in the answers is a difference between Glue, BigLake
-- and Unity, not between the queries. Run it in each account after that
-- cloud's setup file, and keep the output beside the other two.

USE DATABASE snook; USE WAREHOUSE snook_wh;

-- 1. Row counts, all seven tables at once. Should match the estate's own probe
--    for the same business date, and match across the three clouds.
SELECT 'raw.customer_profile' AS t, COUNT(*) AS rows FROM snook.raw.customer_profile
UNION ALL SELECT 'raw.card_txn', COUNT(*) FROM snook.raw.card_txn
UNION ALL SELECT 'raw.branch', COUNT(*) FROM snook.raw.branch
UNION ALL SELECT 'raw.customer_event', COUNT(*) FROM snook.raw.customer_event
UNION ALL SELECT 'silver.customer_dim', COUNT(*) FROM snook.silver.customer_dim
UNION ALL SELECT 'gold.customer_txn_summary', COUNT(*) FROM snook.gold.customer_txn_summary
UNION ALL SELECT 'gold.branch_performance', COUNT(*) FROM snook.gold.branch_performance
UNION ALL SELECT 'gold.digital_engagement', COUNT(*) FROM snook.gold.digital_engagement
ORDER BY 1;

-- 2. The schema Snowflake believes each table has: the type mapping is where a
--    catalog's own opinions show, decimals and timestamps especially.
SELECT table_schema, table_name, column_name, data_type, ordinal_position
FROM snook.information_schema.columns
WHERE table_schema IN ('RAW','SILVER','GOLD')
ORDER BY table_schema, table_name, ordinal_position;

-- 3. Protection survives the trip. The tokenized pan and the encrypted column
--    must still be unreadable through a third-party engine.
SELECT customer_id, pan_token, email_enc FROM snook.raw.customer_profile LIMIT 5;
SELECT card_token, merchant_name, txn_amount FROM snook.raw.card_txn LIMIT 5;

-- 4. Partition pruning: does the engine push the business date into the scan,
--    or read the whole table? Compare bytes scanned in the query profile.
SELECT COUNT(*) FROM snook.raw.card_txn WHERE business_date = '2026-09-01';

-- 5. A join across two namespaces, which is the point of a compute layer.
SELECT b.branch_name, COUNT(*) AS txns, ROUND(SUM(t.txn_amount), 2) AS amount
FROM snook.raw.card_txn t
JOIN snook.raw.branch b ON t.branch_code = b.branch_code
GROUP BY 1 ORDER BY 3 DESC LIMIT 10;

-- 6. The SCD2 dimension read as of a business date, which needs the effective
--    range comparison to work against whatever type the catalog reported.
SELECT COUNT(*) AS current_rows FROM snook.silver.customer_dim WHERE is_current = TRUE;
SELECT customer_id, effective_from, effective_to, is_current
FROM snook.silver.customer_dim
WHERE customer_id IN (SELECT customer_id FROM snook.silver.customer_dim
                      GROUP BY 1 HAVING COUNT(*) > 1 LIMIT 3)
ORDER BY customer_id, effective_from;

-- 7. Gold, joined back to silver: three days of summaries against the dimension.
SELECT s.business_date, COUNT(DISTINCT s.customer_id) AS customers,
       ROUND(SUM(s.total_amount), 2) AS amount
FROM snook.gold.customer_txn_summary s
GROUP BY 1 ORDER BY 1;

-- 8. Does Snowflake see the table's Iceberg history, and how far back?
SELECT * FROM TABLE(INFORMATION_SCHEMA.ICEBERG_TABLE_SNAPSHOTS(
  TABLE_NAME => 'SNOOK.SILVER.CUSTOMER_DIM')) ORDER BY 1;

-- 9. Time travel to the previous snapshot, which is the claim the format makes
--    and the one most likely to differ by catalog.
SELECT COUNT(*) FROM snook.silver.customer_dim AT(TIMESTAMP => DATEADD(hour, -12, CURRENT_TIMESTAMP()));

-- 10. Schema evolution: the day-2 column. Present after a refresh, and NULL for
--     the rows written before it existed rather than an error.
SELECT COUNT(*) AS total, COUNT(loyalty_tier) AS with_tier
FROM snook.raw.customer_profile;

-- 11. Refresh latency. Run this, then land the next day's data, then run it
--     again: AUTO_REFRESH polls every 30 seconds by default.
ALTER ICEBERG TABLE snook.raw.customer_profile REFRESH;
SELECT MAX(business_date) AS latest FROM snook.raw.customer_profile;

-- 12. What the engine refuses. Every one of these should fail, and the message
--     is the finding: the catalog of record is not Snowflake's to change.
-- INSERT INTO snook.raw.branch VALUES ('99999','probe','probe','probe',0);
-- ALTER ICEBERG TABLE snook.raw.branch ADD COLUMN probe STRING;
-- DROP ICEBERG TABLE snook.raw.branch;
