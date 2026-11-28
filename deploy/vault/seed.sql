-- The database side of the rotation-in-progress case: role app still has
-- pw-v1 while Vault's current version says pw-v2.
--   docker exec -i artio-keyring-test-pg psql -U postgres -d artio_keyring < deploy/vault/seed.sql
DROP ROLE IF EXISTS app;
CREATE ROLE app LOGIN PASSWORD 'pw-v1';
CREATE SCHEMA IF NOT EXISTS claims;
DROP TABLE IF EXISTS claims.patient;
CREATE TABLE claims.patient (patient_id integer PRIMARY KEY, name text, dob date);
INSERT INTO claims.patient SELECT g, 'patient-' || g, date '1970-01-01' + g FROM generate_series(1, 250) g;
GRANT USAGE ON SCHEMA claims TO app;
GRANT SELECT ON claims.patient TO app;
