-- One Agent's role on the bus: \set agent, agent_role, tenant and password,
-- then this, as the database's owner. The Master has started, so its tables
-- are here. Safe to run again.
--
-- bus-agent-grants.sql is artio-orchestra's own list of what an Agent may do.
-- It is written for one Agent role: with it alone, any Agent could read every
-- other host's jobs and publish one for another host to run. So each Agent
-- here is a project of its own, which is what the bus names topics and keys
-- by, and its role sees that project's rows and no others. The Master owns the
-- tables, which these policies do not apply to.
SET client_min_messages = warning;
SELECT format('CREATE ROLE %I', :'agent_role')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'agent_role')
\gexec
ALTER ROLE :"agent_role" LOGIN PASSWORD :'password';
BEGIN;
\ir bus-agent-grants.sql
SELECT format('DROP POLICY %I ON %I', policyname, tablename)
FROM pg_policies WHERE schemaname = 'public' AND :'agent_role' = ANY (roles)
\gexec
\set prefix artio-orchestra. :tenant .
\set group artio-orchestra-agent- :agent
\set policy :agent_role _

ALTER TABLE artio_orchestra_bus_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE artio_orchestra_bus_offsets ENABLE ROW LEVEL SECURITY;
ALTER TABLE artio_orchestra_bus_leases ENABLE ROW LEVEL SECURITY;
-- Reads its own project's messages.
\set name :policy read
CREATE POLICY :"name" ON artio_orchestra_bus_messages FOR SELECT TO :"agent_role"
	USING (key = :'agent');
-- Publishes how its jobs went and that it is alive, never work.
\set name :policy publish
CREATE POLICY :"name" ON artio_orchestra_bus_messages FOR INSERT TO :"agent_role"
	WITH CHECK (key = :'agent' AND topic IN (:'prefix' || 'outcomes', :'prefix' || 'child-heartbeats', :'prefix' || 'dead-letter'));
-- Claims (locks) its own work.
\set name :policy claim
CREATE POLICY :"name" ON artio_orchestra_bus_messages FOR UPDATE TO :"agent_role"
	USING (key = :'agent' AND topic IN (:'prefix' || :'agent' || '.work.dispatch', :'prefix' || :'agent' || '.control'));
\set name :policy offsets
CREATE POLICY :"name" ON artio_orchestra_bus_offsets TO :"agent_role"
	USING (consumer_group IN (:'group', :'group' || '-control'));
\set name :policy leases
CREATE POLICY :"name" ON artio_orchestra_bus_leases TO :"agent_role"
	USING (consumer_group IN (:'group', :'group' || '-control'));

-- Its journal of runs and retries is in a schema of its own, which the default
-- search path finds first: a copy of each agent_* table the Master made. Each
-- inherits the Master's, so a column or a check a later release changes there
-- changes here; an index is not inherited, so one added there is made here.
SELECT format('CREATE SCHEMA IF NOT EXISTS %I', :'agent_role')
\gexec
GRANT USAGE ON SCHEMA :"agent_role" TO :"agent_role";
SELECT format('REVOKE ALL ON public.%I FROM %I', tablename, :'agent_role'),
	format('CREATE TABLE IF NOT EXISTS %I.%I (LIKE public.%2$I INCLUDING ALL EXCLUDING CONSTRAINTS) INHERITS (public.%2$I)', :'agent_role', tablename)
FROM pg_tables WHERE schemaname = 'public' AND left(tablename, 6) = 'agent_'
\gexec
WITH existing AS (
	SELECT relnamespace::regnamespace::text AS place, relname, indisunique,
		substring(pg_get_indexdef(indexrelid) FROM ' USING .*') AS definition
	FROM pg_index JOIN pg_class ON pg_class.oid = indrelid
	WHERE left(relname, 6) = 'agent_'
), missing AS (
	SELECT relname, indisunique, definition FROM existing WHERE place = 'public'
	EXCEPT
	SELECT relname, indisunique, definition FROM existing WHERE place = quote_ident(:'agent_role')
)
SELECT format('CREATE %s INDEX ON %I.%I%s', CASE WHEN indisunique THEN 'UNIQUE' END, :'agent_role', relname, definition)
FROM missing
\gexec
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA :"agent_role" TO :"agent_role";
COMMIT;
