-- The settlement team's table, which reverse/chargeback-pg.yaml delivers into.
CREATE SCHEMA IF NOT EXISTS settlement;
CREATE TABLE IF NOT EXISTS settlement.chargebacks (
  txn_id        bigint PRIMARY KEY,
  customer_id   bigint,
  card_number   varchar(19) NOT NULL,
  txn_type      varchar(12),
  txn_amount    numeric(11,2),
  merchant_name varchar(64),
  business_date date
);
