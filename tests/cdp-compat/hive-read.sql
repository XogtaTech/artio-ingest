-- Hive reads every row back, through fetch tasks (no Tez), and the rows are
-- compared with hive-expected.tsv. Apache Hive 3.1.3 ships Tez 0.9, and
-- Iceberg's Hive reader needs Tez 0.10.1 or later to be told which columns a
-- query projects (tez.mrreader.config.update.properties); on 0.9 an
-- aggregate reads the wrong column and fails with ArrayIndexOutOfBounds, on a
-- table Iceberg's own Java writer made (a Spark CTAS) exactly as on these.
-- A fetch task is Iceberg's input format without Tez in between.
SET hive.fetch.task.conversion=more;
SELECT 'accounts', id, branch, qty, rate, balance, name, hex(photo), opened, amount, load_date, loaded_at FROM cdp.accounts;
SELECT 'daily', id, name, load_date FROM cdp.daily WHERE load_date = DATE '2026-12-19';
SELECT 'daily', id, name, load_date FROM cdp.daily WHERE load_date = DATE '2026-12-18';
SELECT 'mf_types', f_zoned_u, f_zoned_s, f_text, f_packed_s, f_packed_u, f_bin_h, f_bin_f, f_bin_d FROM cdp.mf_types;
SELECT 'ints', id, t, ut, us, ui, ubi FROM cdp.ints;
SELECT 'mf_groups', cust_id, cust_name_first_name, cust_name_last_name, cust_addr_city, cust_addr_post_zip, balance FROM cdp.mf_groups;
