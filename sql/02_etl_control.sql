-- =============================================================================
-- 02_etl_control.sql
-- ETL control tables and helper functions. Run as dw_etl.
-- =============================================================================

-- One row per pipeline run.
CREATE TABLE IF NOT EXISTS etl.batch_run (
    batch_id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    business_date    date         NOT NULL,
    started_at       timestamptz  NOT NULL DEFAULT now(),
    finished_at      timestamptz,
    status           varchar(10)  NOT NULL DEFAULT 'RUNNING',
    steps_requested  text,
    scrape_file      text,
    summary          jsonb,
    message          text,
    CONSTRAINT ck_batch_run_status CHECK (status IN ('RUNNING', 'SUCCEEDED', 'FAILED'))
);

-- One row per step inside a run.
CREATE TABLE IF NOT EXISTS etl.step_run (
    step_run_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id         bigint       NOT NULL REFERENCES etl.batch_run (batch_id),
    step_name        varchar(60)  NOT NULL,
    started_at       timestamptz  NOT NULL DEFAULT now(),
    finished_at      timestamptz,
    status           varchar(10)  NOT NULL DEFAULT 'RUNNING',
    rows_affected    bigint,
    details          jsonb,
    message          text,
    CONSTRAINT ck_step_run_status CHECK (status IN ('RUNNING', 'SUCCEEDED', 'FAILED'))
);

-- Aggregated data quality and reconciliation checks (one row per check per run).
CREATE TABLE IF NOT EXISTS etl.dq_result (
    dq_result_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id         bigint       NOT NULL REFERENCES etl.batch_run (batch_id),
    check_group      varchar(30)  NOT NULL,
    check_name       varchar(100) NOT NULL,
    severity         varchar(5)   NOT NULL,
    passed           boolean      NOT NULL,
    failed_count     bigint,
    total_count      bigint,
    details          text,
    checked_at       timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT ck_dq_result_severity CHECK (severity IN ('INFO', 'WARN', 'ERROR'))
);

-- Row-level issues (one row per problem record), for review lists.
CREATE TABLE IF NOT EXISTS etl.dq_issue (
    dq_issue_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id         bigint       NOT NULL REFERENCES etl.batch_run (batch_id),
    source           varchar(10)  NOT NULL,
    entity           varchar(60)  NOT NULL,
    entity_key       text,
    issue_code       varchar(60)  NOT NULL,
    severity         varchar(5)   NOT NULL,
    details          text,
    created_at       timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT ck_dq_issue_source   CHECK (source IN ('ERP', 'CSV', 'SEED', 'DW')),
    CONSTRAINT ck_dq_issue_severity CHECK (severity IN ('INFO', 'WARN', 'ERROR'))
);

-- Days of fact_inventory_daily_snapshot that must be rebuilt because stock
-- movements on or after rebuild_from were added, changed or removed.
-- Written by 43_fact_inventory_movement.sql, consumed by 44_fact_inventory_snapshot.sql
-- in the transaction that rebuilds those days (a failed rebuild leaves the request open).
CREATE TABLE IF NOT EXISTS etl.inventory_rebuild_request (
    request_id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id           bigint NOT NULL REFERENCES etl.batch_run (batch_id),
    rebuild_from       date   NOT NULL,
    movements_changed  integer NOT NULL,
    consumed_batch_id  bigint REFERENCES etl.batch_run (batch_id),
    created_at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS ix_inventory_rebuild_open ON etl.inventory_rebuild_request (rebuild_from)
    WHERE consumed_batch_id IS NULL;

CREATE INDEX IF NOT EXISTS ix_step_run_batch ON etl.step_run (batch_id);
CREATE INDEX IF NOT EXISTS ix_dq_result_batch ON etl.dq_result (batch_id);
CREATE INDEX IF NOT EXISTS ix_dq_issue_batch_code ON etl.dq_issue (batch_id, issue_code);

-- YYYYMMDD integer key for dim_date; NULL becomes the Unknown member -1.
CREATE OR REPLACE FUNCTION etl.date_key(p_date date)
RETURNS integer
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
    SELECT CASE WHEN p_date IS NULL THEN -1
                ELSE (EXTRACT(YEAR FROM p_date)::int * 10000
                      + EXTRACT(MONTH FROM p_date)::int * 100
                      + EXTRACT(DAY FROM p_date)::int)
           END
$$;

-- HHMM smallint key for dim_time; NULL becomes the Unknown member -1.
CREATE OR REPLACE FUNCTION etl.time_key(p_ts timestamp)
RETURNS smallint
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
    SELECT CASE WHEN p_ts IS NULL THEN -1::smallint
                ELSE (EXTRACT(HOUR FROM p_ts)::int * 100 + EXTRACT(MINUTE FROM p_ts)::int)::smallint
           END
$$;

-- MD5 of the listed values; NULLs are encoded so (NULL,'a') and ('a',NULL) differ.
CREATE OR REPLACE FUNCTION etl.row_hash(VARIADIC p_values text[])
RETURNS char(32)
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
    SELECT md5(array_to_string(p_values, '|', '<NULL>'))::char(32)
$$;

-- Quick operational overview of recent runs.
CREATE OR REPLACE VIEW etl.v_batch_overview AS
SELECT b.batch_id,
       b.business_date,
       b.status,
       b.started_at,
       b.finished_at,
       b.finished_at - b.started_at                                         AS duration,
       (SELECT count(*) FROM etl.dq_result r
         WHERE r.batch_id = b.batch_id AND NOT r.passed AND r.severity = 'ERROR') AS failed_error_checks,
       (SELECT count(*) FROM etl.dq_result r
         WHERE r.batch_id = b.batch_id AND NOT r.passed AND r.severity = 'WARN')  AS failed_warning_checks,
       (SELECT count(*) FROM etl.dq_issue i WHERE i.batch_id = b.batch_id)     AS row_issues,
       b.scrape_file,
       b.message
FROM etl.batch_run b
ORDER BY b.batch_id DESC;
