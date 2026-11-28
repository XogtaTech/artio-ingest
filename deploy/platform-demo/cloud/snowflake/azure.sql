-- Snowflake on Azure, reading the Unity Catalog this estate writes.
--
-- Run in a Snowflake account provisioned in Azure East US, as ACCOUNTADMIN.
-- Read only: Unity stays the catalog of record and the loader on the laptop
-- stays the only writer.
--
-- The tables here are Unity *managed* Iceberg tables, so their files sit in
-- Unity's own storage and no external volume is created: Unity vends the
-- storage credential with each table, which is what ACCESS_DELEGATION_MODE
-- turns on. This is the one cloud of the three where Snowflake never needs a
-- path to the bucket of its own.

USE ROLE ACCOUNTADMIN;
CREATE DATABASE IF NOT EXISTS artio;
CREATE WAREHOUSE IF NOT EXISTS artio_wh WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60;
USE DATABASE artio; USE WAREHOUSE artio_wh;

-- 1. In Databricks, once. The estate's service principal already holds
--    EXTERNAL_USE_SCHEMA on the catalog and the metastore already has
--    External data access on, both from the day-12 setup, so the only new
--    thing is a Databricks-issued OAuth secret for it:
--
--      Workspace, Settings, Identity and access, Service principals,
--      artio-demo-runner, Secrets, Generate secret.
--
--    This is a *Databricks* OAuth secret, not the Entra client secret the
--    loader uses. Unity's own token endpoint (/oidc/v1/token) will not accept
--    an Entra credential, and the Iceberg REST endpoint the loader talks to
--    will not accept this one; the same principal ends up with two secrets.
--    Put it in Vault beside the rest:
--
--      vault/put.sh cloud/databricks DATABRICKS_OAUTH_CLIENT_ID DATABRICKS_OAUTH_SECRET

CREATE OR REPLACE CATALOG INTEGRATION artio_unity
  CATALOG_SOURCE = ICEBERG_REST
  TABLE_FORMAT = ICEBERG
  REST_CONFIG = (
    CATALOG_URI = 'https://adb-7405616010702955.15.azuredatabricks.net/api/2.1/unity-catalog/iceberg-rest'
    CATALOG_NAME = 'artio_demo_dbx'
    ACCESS_DELEGATION_MODE = VENDED_CREDENTIALS
  )
  REST_AUTHENTICATION = (
    TYPE = OAUTH
    OAUTH_TOKEN_URI = 'https://adb-7405616010702955.15.azuredatabricks.net/oidc/v1/token'
    OAUTH_CLIENT_ID = '<the service principal application id>'
    OAUTH_CLIENT_SECRET = '<the Databricks OAuth secret>'
    OAUTH_ALLOWED_SCOPES = ( 'all-apis' )
  )
  ENABLED = TRUE;

SELECT SYSTEM$VERIFY_CATALOG_INTEGRATION('artio_unity');

-- 2. The tables, named exactly as on AWS and GCP. No EXTERNAL_VOLUME: the
--    credential arrives with the table.
CREATE SCHEMA IF NOT EXISTS artio.raw;
CREATE SCHEMA IF NOT EXISTS artio.silver;
CREATE SCHEMA IF NOT EXISTS artio.gold;

CREATE OR REPLACE ICEBERG TABLE artio.raw.customer_profile
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'raw'
  CATALOG_TABLE_NAME = 'customer_profile' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.raw.card_txn
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'raw'
  CATALOG_TABLE_NAME = 'card_txn' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.raw.branch
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'raw'
  CATALOG_TABLE_NAME = 'branch' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.raw.customer_event
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'raw'
  CATALOG_TABLE_NAME = 'customer_event' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.silver.customer_dim
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'silver'
  CATALOG_TABLE_NAME = 'customer_dim' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.gold.customer_txn_summary
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'gold'
  CATALOG_TABLE_NAME = 'customer_txn_summary' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.gold.branch_performance
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'gold'
  CATALOG_TABLE_NAME = 'branch_performance' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.gold.digital_engagement
  CATALOG = 'artio_unity' CATALOG_NAMESPACE = 'gold'
  CATALOG_TABLE_NAME = 'digital_engagement' AUTO_REFRESH = TRUE;

-- 3. Then run probe.sql in this account.
