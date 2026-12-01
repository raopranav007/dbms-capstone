-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 09    : CO4 – Star schema for utilisation analytics + ETL procedure
-- Grain of the fact table: one row per (booking, resource).
--
--              dim_date      dim_time_slot
--                   \          /
--   dim_resource -- FACT_RESOURCE_BOOKING -- dim_department
-- =====================================================================
\pset pager off
CREATE SCHEMA IF NOT EXISTS dw;
SET client_min_messages = warning;

DROP TABLE IF EXISTS dw.fact_resource_booking, dw.dim_date, dw.dim_time_slot, dw.dim_resource, dw.dim_department, dw.etl_run_log CASCADE;

CREATE TABLE dw.dim_date (
    date_key     INT PRIMARY KEY,                   -- yyyymmdd
    full_date    DATE NOT NULL UNIQUE,
    day_of_month SMALLINT, month_no SMALLINT, month_name VARCHAR(10), quarter SMALLINT, year SMALLINT,
    day_name     VARCHAR(10), is_weekend BOOLEAN, academic_term VARCHAR(12));

CREATE TABLE dw.dim_time_slot (
    slot_key   SMALLINT PRIMARY KEY,                -- hour of day 0-23
    slot_label VARCHAR(15), day_part VARCHAR(10));

CREATE TABLE dw.dim_resource (
    resource_key  SERIAL PRIMARY KEY,
    resource_id   INT NOT NULL UNIQUE,              -- natural (business) key
    resource_code VARCHAR(20), resource_name VARCHAR(80), type_name VARCHAR(40),
    room_code VARCHAR(15), building_name VARCHAR(80), owner_dept VARCHAR(10), capacity SMALLINT);

CREATE TABLE dw.dim_department (
    dept_key  SERIAL PRIMARY KEY,
    dept_id   INT NOT NULL UNIQUE,
    dept_code VARCHAR(10), dept_name VARCHAR(80));

CREATE TABLE dw.fact_resource_booking (
    booking_id      INT NOT NULL,
    resource_key    INT NOT NULL REFERENCES dw.dim_resource,
    date_key        INT NOT NULL REFERENCES dw.dim_date,
    slot_key        SMALLINT NOT NULL REFERENCES dw.dim_time_slot,
    dept_key        INT NOT NULL REFERENCES dw.dim_department,
    booking_status  VARCHAR(12) NOT NULL,
    booked_hours    NUMERIC(6,2) NOT NULL,         -- measures
    used_hours      NUMERIC(6,2) NOT NULL DEFAULT 0,
    attendees       SMALLINT,
    actual_users    SMALLINT,
    is_no_show      SMALLINT NOT NULL DEFAULT 0,
    is_cancelled    SMALLINT NOT NULL DEFAULT 0,
    PRIMARY KEY (booking_id, resource_key));

CREATE TABLE dw.etl_run_log (
    run_id BIGSERIAL PRIMARY KEY, started_at TIMESTAMP, finished_at TIMESTAMP, fact_rows INT, status TEXT);

-- ---------------------------------------------------------------- ETL procedure (Extract-Transform-Load)
CREATE OR REPLACE PROCEDURE dw.sp_etl_refresh()
LANGUAGE plpgsql AS $$
DECLARE v_run BIGINT; v_rows INT;
BEGIN
    INSERT INTO dw.etl_run_log(started_at, status) VALUES (clock_timestamp(), 'RUNNING') RETURNING run_id INTO v_run;

    -- dim_date: every day covered by bookings (+ calendar attributes)
    INSERT INTO dw.dim_date
    SELECT to_char(d,'YYYYMMDD')::int, d, EXTRACT(DAY FROM d), EXTRACT(MONTH FROM d), to_char(d,'Mon'),
           EXTRACT(QUARTER FROM d), EXTRACT(YEAR FROM d), to_char(d,'Dy'), EXTRACT(ISODOW FROM d) IN (6,7),
           CASE WHEN EXTRACT(MONTH FROM d) BETWEEN 1 AND 6 THEN 'EVEN-SEM' ELSE 'ODD-SEM' END
    FROM generate_series((SELECT min(start_ts)::date FROM booking), (SELECT max(start_ts)::date FROM booking), INTERVAL '1 day') g(d)
    ON CONFLICT (date_key) DO NOTHING;

    INSERT INTO dw.dim_time_slot
    SELECT h, lpad(h::text,2,'0') || ':00-' || lpad((h+1)::text,2,'0') || ':00',
           CASE WHEN h < 12 THEN 'Morning' WHEN h < 16 THEN 'Afternoon' ELSE 'Evening' END
    FROM generate_series(0, 23) h ON CONFLICT DO NOTHING;

    -- SCD Type 1 upserts (overwrite changed attributes)
    INSERT INTO dw.dim_resource(resource_id, resource_code, resource_name, type_name, room_code, building_name, owner_dept, capacity)
    SELECT r.resource_id, r.resource_code, r.resource_name, t.type_name, l.room_code, bl.building_name, d.dept_code, r.capacity
    FROM resource r JOIN resource_type t USING (type_id) JOIN location l USING (location_id)
    JOIN building bl ON bl.building_id = l.building_id JOIN department d ON d.dept_id = r.owner_dept_id
    ON CONFLICT (resource_id) DO UPDATE SET resource_code = EXCLUDED.resource_code, resource_name = EXCLUDED.resource_name,
        type_name = EXCLUDED.type_name, room_code = EXCLUDED.room_code, building_name = EXCLUDED.building_name,
        owner_dept = EXCLUDED.owner_dept, capacity = EXCLUDED.capacity;

    INSERT INTO dw.dim_department(dept_id, dept_code, dept_name)
    SELECT dept_id, dept_code, dept_name FROM department
    ON CONFLICT (dept_id) DO UPDATE SET dept_code = EXCLUDED.dept_code, dept_name = EXCLUDED.dept_name;

    -- fact: full refresh (small data); an incremental version would filter on created_at > last run
    TRUNCATE dw.fact_resource_booking;
    INSERT INTO dw.fact_resource_booking
    SELECT b.booking_id, dr.resource_key, to_char(b.start_ts,'YYYYMMDD')::int, EXTRACT(HOUR FROM b.start_ts)::smallint, dd.dept_key,
           b.status,
           ROUND(EXTRACT(EPOCH FROM b.end_ts - b.start_ts) / 3600, 2),
           COALESCE(ROUND(EXTRACT(EPOCH FROM u.check_out - u.check_in) / 3600, 2), 0),
           b.attendees, u.actual_users,
           CASE WHEN b.status = 'APPROVED' AND b.end_ts < now() AND u.usage_id IS NULL THEN 1 ELSE 0 END,
           CASE WHEN b.status = 'CANCELLED' THEN 1 ELSE 0 END
    FROM booking b
    JOIN booking_item bi ON bi.booking_id = b.booking_id
    JOIN dw.dim_resource dr ON dr.resource_id = bi.resource_id
    JOIN app_user au ON au.user_id = b.user_id
    JOIN dw.dim_department dd ON dd.dept_id = au.dept_id
    LEFT JOIN usage_log u ON u.booking_id = bi.booking_id AND u.resource_id = bi.resource_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    UPDATE dw.etl_run_log SET finished_at = clock_timestamp(), fact_rows = v_rows, status = 'SUCCESS' WHERE run_id = v_run;
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'ETL failed: %', SQLERRM;     -- the whole load is rolled back (atomic ETL)
    RAISE;
END $$;

CALL dw.sp_etl_refresh();
SELECT * FROM dw.etl_run_log ORDER BY run_id DESC LIMIT 1;

\echo '== DW-Q1  Booked vs used hours and no-show rate by resource type and month (star join)'
SELECT r.type_name, d.year, d.month_name, SUM(f.booked_hours) AS booked_h, SUM(f.used_hours) AS used_h,
       ROUND(100.0 * SUM(f.used_hours) / NULLIF(SUM(f.booked_hours), 0), 1) AS usage_efficiency_pct,
       SUM(f.is_no_show) AS no_shows
FROM dw.fact_resource_booking f
JOIN dw.dim_resource r USING (resource_key) JOIN dw.dim_date d USING (date_key)
WHERE f.booking_status IN ('APPROVED','COMPLETED')
GROUP BY r.type_name, d.year, d.month_no, d.month_name ORDER BY r.type_name, d.year, d.month_no;

\echo '== DW-Q2  CUBE: demand by day-part x building (all subtotal combinations)'
SELECT COALESCE(t.day_part,'ALL') AS day_part, COALESCE(r.building_name,'ALL') AS building, SUM(f.booked_hours) AS booked_hours
FROM dw.fact_resource_booking f JOIN dw.dim_time_slot t USING (slot_key) JOIN dw.dim_resource r USING (resource_key)
WHERE f.booking_status IN ('APPROVED','COMPLETED')
GROUP BY CUBE (t.day_part, r.building_name) ORDER BY 1, 2;

\echo '== DW-Q3  Capacity planning: weekday vs weekend demand per department'
SELECT dp.dept_code, d.is_weekend, count(*) AS bookings, SUM(f.booked_hours) AS hours
FROM dw.fact_resource_booking f JOIN dw.dim_department dp USING (dept_key) JOIN dw.dim_date d USING (date_key)
GROUP BY dp.dept_code, d.is_weekend ORDER BY dp.dept_code, d.is_weekend;

GRANT USAGE ON SCHEMA dw TO p1_management;
GRANT SELECT ON ALL TABLES IN SCHEMA dw TO p1_management;
