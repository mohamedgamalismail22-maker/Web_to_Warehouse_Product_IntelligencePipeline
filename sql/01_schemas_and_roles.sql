-- =============================================================================
-- 01_schemas_and_roles.sql
-- Creates the five warehouse schemas and the read permissions for dw_reader.
-- Run as dw_etl (the database owner). "python main.py init-db" runs it.
--
--   etl  control tables: batch and step log, data quality results and issues
--   stg  raw landing: 24 ERP mirrors and the raw CSV rows (truncated every run)
--   int  integration: cleaned CSV, parsed specs, raw archive, business seed files
--   dw   star schemas: dimensions, facts and the product match bridge
--   rpt  reporting views for analysts and BI tools
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS etl;
CREATE SCHEMA IF NOT EXISTS stg;
CREATE SCHEMA IF NOT EXISTS int;
CREATE SCHEMA IF NOT EXISTS dw;
CREATE SCHEMA IF NOT EXISTS rpt;

COMMENT ON SCHEMA etl IS 'ETL control: batch runs, step runs, data quality results and issues';
COMMENT ON SCHEMA stg IS 'Raw landing area: ERP mirrors and raw CSV rows, truncated and reloaded every run';
COMMENT ON SCHEMA int IS 'Integration layer: cleaned CSV, parsed specs, permanent raw archive, business seed files';
COMMENT ON SCHEMA dw  IS 'Dimensional model: 16 dimensions, 15 facts and 1 product match bridge';
COMMENT ON SCHEMA rpt IS 'Reporting views for BI tools';

-- Only the ETL role works in etl, stg and int.
REVOKE ALL ON SCHEMA etl, stg, int FROM PUBLIC;

-- Readers see the dimensional model and the reporting views.
GRANT USAGE ON SCHEMA dw, rpt TO dw_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA dw, rpt TO dw_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA dw  GRANT SELECT ON TABLES TO dw_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA rpt GRANT SELECT ON TABLES TO dw_reader;
