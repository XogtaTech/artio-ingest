-- The bus's PostgreSQL roles. deploy.sh runs this inside the bus's pod, as
-- the bootstrap login over the local socket, with the two passwords set
-- first as psql variables (master_password, agent_password). Idempotent:
-- a re-run resets the attributes and the passwords to what is here.
--
--   artio_orchestra_master  owns the database and every table in it: the
--                           master's state and registry, the bus, the
--                           agents' journal. Runs the master's migrations.
--                           Neither superuser nor able to make roles or
--                           databases.
--   artio_orchestra_agent   connects, and holds only the rows granted by
--                           artio-orchestra's deploy/postgres/
--                           bus-agent-grants.sql (deploy.sh applies it
--                           once the master has made the tables).
--
-- The bootstrap login (POSTGRES_USER, a superuser) is refused over the
-- network by pg_hba.conf (k8s/bus-postgres.yaml); nothing is given it.
\set ON_ERROR_STOP on
SELECT 'CREATE ROLE artio_orchestra_master' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'artio_orchestra_master') \gexec
SELECT 'CREATE ROLE artio_orchestra_agent' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'artio_orchestra_agent') \gexec
ALTER ROLE artio_orchestra_master WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'master_password';
ALTER ROLE artio_orchestra_agent WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'agent_password';
ALTER DATABASE "artio-orchestra" OWNER TO artio_orchestra_master;
-- PUBLIC's default CONNECT and TEMPORARY go: only the two roles connect,
-- and the agent's may not make even a temporary table.
REVOKE ALL ON DATABASE "artio-orchestra" FROM PUBLIC;
GRANT CONNECT ON DATABASE "artio-orchestra" TO artio_orchestra_agent;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
-- A bus from before the roles: its tables were made by the bootstrap login.
SELECT format('ALTER TABLE public.%I OWNER TO artio_orchestra_master', tablename)
  FROM pg_tables WHERE schemaname = 'public' AND tableowner <> 'artio_orchestra_master' \gexec
