-- =============================================================================
-- 00_create_database.sql
-- Creates the ETL login role (dw_etl), the read-only group role (dw_reader)
-- and the appliance_dw database owned by dw_etl.
--
-- Run ONCE with psql as the PostgreSQL superuser (normally "postgres"):
--   psql -U postgres -h localhost -v etl_password="YourStrongPassword" -f sql/00_create_database.sql
--
-- Safe to re-run: every object is created only when it does not exist yet.
-- This is the only script that needs superuser rights and psql meta-commands.
-- =============================================================================
\set ON_ERROR_STOP on

\if :{?etl_password}
\else
  \echo 'ERROR: pass the dw_etl password, e.g. -v etl_password="YourStrongPassword"'
  \quit
\endif

-- Login role used by the Python ETL; it owns every warehouse object.
SELECT format('CREATE ROLE dw_etl LOGIN PASSWORD %L', :'etl_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dw_etl')
\gexec

-- Group role for analysts and BI tools: grant it to individual login roles.
SELECT 'CREATE ROLE dw_reader NOLOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dw_reader')
\gexec

SELECT 'CREATE DATABASE appliance_dw OWNER dw_etl ENCODING ''UTF8'' TEMPLATE template0'
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'appliance_dw')
\gexec

REVOKE ALL ON DATABASE appliance_dw FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE appliance_dw TO dw_etl;
GRANT CONNECT ON DATABASE appliance_dw TO dw_reader;

\echo 'appliance_dw database and roles are ready. Next: python main.py init-db'
