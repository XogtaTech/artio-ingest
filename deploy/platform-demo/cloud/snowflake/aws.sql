-- Snowflake on AWS, reading the AWS Glue Iceberg catalog this estate writes.
--
-- Run in a Snowflake account provisioned in AWS us-east-1, as ACCOUNTADMIN.
-- Nothing here writes: the tables are unmanaged, Glue remains the catalog of
-- record, and the loader on the laptop stays the only writer.
--
-- Two round trips are unavoidable. The IAM role's trust policy needs values
-- Snowflake only prints after the integration exists, so step 2 and step 4
-- each end in a DESCRIBE whose output goes into AWS before the next step.

USE ROLE ACCOUNTADMIN;
CREATE DATABASE IF NOT EXISTS snook;
CREATE WAREHOUSE IF NOT EXISTS snook_wh WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60;
USE DATABASE snook; USE WAREHOUSE snook_wh;

-- 1. In AWS, once: a role Snowflake assumes, with read on Glue and on the
--    bucket. Trust policy is filled in from the DESCRIBEs below.
--
--    aws iam create-role --role-name snowflake-reader \
--      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[
--        {"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::000000000000:root"},
--         "Action":"sts:AssumeRole"}]}'
--    aws iam put-role-policy --role-name snowflake-reader --policy-name read \
--      --policy-document '{"Version":"2012-10-17","Statement":[
--        {"Effect":"Allow","Action":["glue:GetCatalog","glue:GetDatabase","glue:GetDatabases",
--          "glue:GetTable","glue:GetTables"],"Resource":"*"},
--        {"Effect":"Allow","Action":["s3:GetObject","s3:GetObjectVersion"],
--         "Resource":"arn:aws:s3:::snook-demo-749771281141-260905/*"},
--        {"Effect":"Allow","Action":["s3:ListBucket","s3:GetBucketLocation"],
--         "Resource":"arn:aws:s3:::snook-demo-749771281141-260905"}]}'

-- 2. The catalog integration. CATALOG_NAME is the AWS account id: Glue's
--    REST surface treats the account as the catalog.
CREATE OR REPLACE CATALOG INTEGRATION snook_glue
  CATALOG_SOURCE = ICEBERG_REST
  TABLE_FORMAT = ICEBERG
  REST_CONFIG = (
    CATALOG_URI = 'https://glue.us-east-1.amazonaws.com/iceberg'
    CATALOG_API_TYPE = AWS_GLUE
    CATALOG_NAME = '749771281141'
  )
  REST_AUTHENTICATION = (
    TYPE = SIGV4
    SIGV4_IAM_ROLE = 'arn:aws:iam::749771281141:role/snowflake-reader'
    SIGV4_SIGNING_REGION = 'us-east-1'
  )
  ENABLED = TRUE;

-- Put GLUE_AWS_IAM_USER_ARN into the role's Principal and GLUE_AWS_EXTERNAL_ID
-- into the sts:ExternalId condition, then continue.
DESCRIBE CATALOG INTEGRATION snook_glue;

-- 3. The external volume. Glue does not vend credentials, so Snowflake reads
--    the Parquet directly and needs its own path to the bucket.
CREATE OR REPLACE EXTERNAL VOLUME snook_s3
  STORAGE_LOCATIONS = ((
    NAME = 'snook-us-east-1'
    STORAGE_PROVIDER = 'S3'
    STORAGE_BASE_URL = 's3://snook-demo-749771281141-260905/'
    STORAGE_AWS_ROLE_ARN = 'arn:aws:iam::749771281141:role/snowflake-reader'
  ))
  ALLOW_WRITES = FALSE;

-- Same errand again: STORAGE_AWS_IAM_USER_ARN and STORAGE_AWS_EXTERNAL_ID
-- from here go into the same role's trust policy, as a second statement.
DESCRIBE EXTERNAL VOLUME snook_s3;
SELECT SYSTEM$VERIFY_EXTERNAL_VOLUME('snook_s3');
SELECT SYSTEM$VERIFY_CATALOG_INTEGRATION('snook_glue');

-- 4. The tables. One Snowflake schema per Iceberg namespace, names unchanged,
--    so the probe file runs identically against all three clouds.
CREATE SCHEMA IF NOT EXISTS snook.raw;
CREATE SCHEMA IF NOT EXISTS snook.silver;
CREATE SCHEMA IF NOT EXISTS snook.gold;

CREATE OR REPLACE ICEBERG TABLE snook.raw.customer_profile
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'customer_profile' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.raw.card_txn
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'card_txn' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.raw.branch
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'branch' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.raw.customer_event
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'customer_event' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.silver.customer_dim
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'silver' CATALOG_TABLE_NAME = 'customer_dim' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.gold.customer_txn_summary
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'gold' CATALOG_TABLE_NAME = 'customer_txn_summary' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.gold.branch_performance
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'gold' CATALOG_TABLE_NAME = 'branch_performance' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE snook.gold.digital_engagement
  EXTERNAL_VOLUME = 'snook_s3' CATALOG = 'snook_glue'
  CATALOG_NAMESPACE = 'gold' CATALOG_TABLE_NAME = 'digital_engagement' AUTO_REFRESH = TRUE;

-- 5. Then run probe.sql in this account.
