-- Snowflake on GCP, reading the BigLake Iceberg catalog this estate writes.
--
-- Run in a Snowflake account provisioned in GCP, as ACCOUNTADMIN. Read only:
-- BigLake stays the catalog of record and the loader stays the only writer.
--
-- BigLake authenticates Snowflake by workload identity federation rather than
-- a key, so the first statement produces a URL that has to exist in Google
-- before the integration can be created.

USE ROLE ACCOUNTADMIN;
CREATE DATABASE IF NOT EXISTS artio;
CREATE WAREHOUSE IF NOT EXISTS artio_wh WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60;
USE DATABASE artio; USE WAREHOUSE artio_wh;

-- 1. Snowflake's OIDC issuer, for the pool below.
SELECT SYSTEM$GET_WORKLOAD_IDENTITY_ISSUER_URL();

-- 2. In Cloud Shell, once. The audience the integration names is the provider's
--    full resource name; the principal that gets the roles comes from step 4.
--
--    export P=artio-demo-260905
--    export N=$(gcloud projects describe $P --format='value(projectNumber)')
--    gcloud iam workload-identity-pools create snowflake --location=global \
--      --project=$P --display-name=snowflake
--    gcloud iam workload-identity-pools providers create-oidc snowflake \
--      --location=global --workload-identity-pool=snowflake --project=$P \
--      --issuer-uri='<the URL from step 1>' \
--      --attribute-mapping='google.subject=assertion.sub'
--    echo "audience: //iam.googleapis.com/projects/$N/locations/global/workloadIdentityPools/snowflake/providers/snowflake"

CREATE OR REPLACE CATALOG INTEGRATION artio_biglake
  CATALOG_SOURCE = ICEBERG_REST
  TABLE_FORMAT = ICEBERG
  REST_CONFIG = (
    CATALOG_URI = 'https://biglake.googleapis.com/iceberg/v1/restcatalog'
    -- The warehouse the loader names. BigLake also accepts a bare GCS prefix
    -- here for its older shape; this estate uses a named catalog.
    CATALOG_NAME = 'bl://projects/artio-demo-260905/catalogs/artio_demo'
    ADDITIONAL_HEADERS = ( 'x-goog-user-project' = 'artio-demo-260905' )
  )
  REST_AUTHENTICATION = (
    TYPE = OAUTH
    OAUTH_GRANT_TYPE = TOKEN_EXCHANGE
    OAUTH_TOKEN_URI = 'https://sts.googleapis.com/v1/token'
    OAUTH_AUDIENCE = '//iam.googleapis.com/projects/<project number>/locations/global/workloadIdentityPools/snowflake/providers/snowflake'
    OAUTH_ALLOWED_SCOPES = ( 'https://www.googleapis.com/auth/bigquery' )
  )
  ENABLED = TRUE;

-- 3. WORKLOAD_IDENTITY_FEDERATION_SUBJECT from here is the subject to grant.
DESCRIBE CATALOG INTEGRATION artio_biglake;

-- 4. In Cloud Shell, with that subject:
--    export S='principal://iam.googleapis.com/projects/'$N'/locations/global/workloadIdentityPools/snowflake/subject/<subject>'
--    gcloud projects add-iam-policy-binding $P --member="$S" --role=roles/biglake.viewer
--    gcloud projects add-iam-policy-binding $P --member="$S" --role=roles/serviceusage.serviceUsageConsumer
--    gcloud storage buckets add-iam-policy-binding \
--      gs://artio-demo-artio-demo-260905-260905 --member="$S" --role=roles/storage.objectViewer

-- 5. The external volume, for the Parquet itself.
CREATE OR REPLACE EXTERNAL VOLUME artio_gcs
  STORAGE_LOCATIONS = ((
    NAME = 'artio-gcs'
    STORAGE_PROVIDER = 'GCS'
    STORAGE_BASE_URL = 'gcs://artio-demo-artio-demo-260905-260905/'
  ))
  ALLOW_WRITES = FALSE;

-- STORAGE_GCP_SERVICE_ACCOUNT from here needs roles/storage.objectViewer on
-- the same bucket.
DESCRIBE EXTERNAL VOLUME artio_gcs;
SELECT SYSTEM$VERIFY_EXTERNAL_VOLUME('artio_gcs');
SELECT SYSTEM$VERIFY_CATALOG_INTEGRATION('artio_biglake');

-- 6. The tables, named exactly as on AWS.
CREATE SCHEMA IF NOT EXISTS artio.raw;
CREATE SCHEMA IF NOT EXISTS artio.silver;
CREATE SCHEMA IF NOT EXISTS artio.gold;

CREATE OR REPLACE ICEBERG TABLE artio.raw.customer_profile
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'customer_profile' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.raw.card_txn
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'card_txn' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.raw.branch
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'branch' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.raw.customer_event
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'raw' CATALOG_TABLE_NAME = 'customer_event' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.silver.customer_dim
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'silver' CATALOG_TABLE_NAME = 'customer_dim' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.gold.customer_txn_summary
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'gold' CATALOG_TABLE_NAME = 'customer_txn_summary' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.gold.branch_performance
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'gold' CATALOG_TABLE_NAME = 'branch_performance' AUTO_REFRESH = TRUE;
CREATE OR REPLACE ICEBERG TABLE artio.gold.digital_engagement
  EXTERNAL_VOLUME = 'artio_gcs' CATALOG = 'artio_biglake'
  CATALOG_NAMESPACE = 'gold' CATALOG_TABLE_NAME = 'digital_engagement' AUTO_REFRESH = TRUE;

-- 7. Then run probe.sql in this account.
