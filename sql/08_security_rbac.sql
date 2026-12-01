-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 08    : Security – RBAC (DCL), row-level security, SQL-injection (CO3)
-- Must be run by a superuser / role with CREATEROLE.
-- Lines that print "permission denied" are EXPECTED (negative tests).
-- =====================================================================
\pset pager off

-- ---------------------------------------------------------------- 1. Group roles (NOLOGIN) = job functions
DO $$
DECLARE r TEXT;
BEGIN
  FOREACH r IN ARRAY ARRAY['p1_student','p1_faculty','p1_coordinator','p1_admin','p1_maintenance','p1_management'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN EXECUTE format('CREATE ROLE %I NOLOGIN', r); END IF;
  END LOOP;
  -- login accounts (demo passwords – change them in a real deployment)
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p1_stu_demo')   THEN CREATE ROLE p1_stu_demo   LOGIN PASSWORD 'Stu#Demo2026'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p1_coord_demo') THEN CREATE ROLE p1_coord_demo LOGIN PASSWORD 'Crd#Demo2026'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p1_app')        THEN CREATE ROLE p1_app        LOGIN PASSWORD 'App#Demo2026'; END IF;
END $$;
GRANT p1_student     TO p1_stu_demo;
GRANT p1_coordinator TO p1_coord_demo;
GRANT p1_faculty     TO p1_app;          -- the web application's pooled account

-- ---------------------------------------------------------------- 2. Principle of least privilege
REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL PROCEDURES IN SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO p1_student, p1_faculty, p1_coordinator, p1_admin, p1_maintenance, p1_management;

-- Students: read catalogue + public schedule, book ONLY through procedures, see only their own bookings (RLS below)
GRANT SELECT ON resource, resource_type, location, building, v_public_schedule, v_current_availability TO p1_student;
GRANT SELECT ON booking, booking_item TO p1_student;
GRANT EXECUTE ON FUNCTION fn_is_resource_available(INT, TIMESTAMP, TIMESTAMP), fn_conflict_count(INT, TIMESTAMP, TIMESTAMP, INT) TO p1_student, p1_faculty;
GRANT EXECUTE ON PROCEDURE sp_create_booking, sp_cancel_booking, sp_record_usage TO p1_student, p1_faculty;

-- Faculty: everything students have + booking details report
GRANT p1_student TO p1_faculty;
GRANT SELECT ON v_booking_details TO p1_faculty;
GRANT EXECUTE ON PROCEDURE sp_reschedule_booking TO p1_faculty;

-- Coordinators: approve, manage resources in their area
GRANT p1_faculty TO p1_coordinator;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO p1_coordinator;
GRANT INSERT, UPDATE ON resource, location, maintenance TO p1_coordinator;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO p1_coordinator;
GRANT EXECUTE ON PROCEDURE sp_decide_booking TO p1_coordinator;

-- Maintenance staff: only maintenance work
GRANT SELECT ON resource, location, maintenance TO p1_maintenance;
GRANT UPDATE (status, end_ts, cost) ON maintenance TO p1_maintenance;     -- column-level privilege

-- Management: read-only analytics
GRANT SELECT ON v_resource_utilization_30d, v_booking_details, v_current_availability TO p1_management;
GRANT EXECUTE ON FUNCTION fn_monthly_utilization_report(DATE), fn_resource_utilization_pct(INT, DATE, DATE) TO p1_management;

-- Admin: full DML, no DDL ownership
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO p1_admin;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO p1_admin;
GRANT EXECUTE ON ALL PROCEDURES IN SCHEMA public TO p1_admin;

-- Audit table is append-only for everybody except the owner
REVOKE UPDATE, DELETE ON booking_audit FROM p1_admin, p1_coordinator;

-- ---------------------------------------------------------------- 3. Row-Level Security: students see only their own bookings
-- The application sets:  SET app.current_user_id = '<user_id>'  after login.
ALTER TABLE booking ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pol_booking_owner ON booking;
DROP POLICY IF EXISTS pol_booking_staff ON booking;
CREATE POLICY pol_booking_owner ON booking FOR SELECT TO p1_student
       USING (user_id = NULLIF(current_setting('app.current_user_id', true), '')::int);
CREATE POLICY pol_booking_staff ON booking FOR ALL TO p1_coordinator, p1_admin, p1_management USING (true) WITH CHECK (true);
-- (table owner and SECURITY DEFINER procedures bypass RLS, so booking still works through procedures)

-- ---------------------------------------------------------------- 4. Privilege tests
\echo '--- RBAC test 1: student tries to insert a booking directly (bypassing rules) -> permission denied'
SET ROLE p1_stu_demo;
INSERT INTO booking(booking_ref, user_id, purpose, start_ts, end_ts) VALUES ('HACK', 1, 'x', now(), now() + interval '1 h');
RESET ROLE;

\echo '--- RBAC test 2: student tries to read other users'' e-mail/phone -> permission denied'
SET ROLE p1_stu_demo;
SELECT email, phone FROM app_user LIMIT 1;
RESET ROLE;

\echo '--- RBAC test 3: RLS – student 1 sees only his/her own bookings'
SET ROLE p1_stu_demo;
SET app.current_user_id = '1';
SELECT count(*) AS my_visible_bookings, count(DISTINCT user_id) AS distinct_owners FROM booking;
RESET app.current_user_id;
RESET ROLE;

\echo '--- RBAC test 4: student CAN book a projector through the procedure (SECURITY DEFINER)'
SET ROLE p1_stu_demo;
SET app.current_user_id = '1';
BEGIN;
CALL sp_create_booking(1, ARRAY['PRJ-008'], (CURRENT_DATE + 50) + TIME '10:00', (CURRENT_DATE + 50) + TIME '11:00', 'RBAC demo', 1, NULL, NULL);
ROLLBACK;
\echo '--- RBAC test 4b: the same student tries to book on behalf of user 2 -> rejected'
CALL sp_create_booking(2, ARRAY['PRJ-008'], (CURRENT_DATE + 50) + TIME '10:00', (CURRENT_DATE + 50) + TIME '11:00', 'impersonation', 1, NULL, NULL);
RESET app.current_user_id;
RESET ROLE;

\echo '--- RBAC test 5: maintenance staff may update only status/end_ts/cost, not the issue text'
SET ROLE p1_maintenance;
UPDATE maintenance SET issue = 'tampered' WHERE maintenance_id = 1;          -- permission denied
BEGIN; UPDATE maintenance SET cost = cost WHERE maintenance_id = 1; ROLLBACK; -- allowed
RESET ROLE;

\echo '--- RBAC test 6: coordinator cannot erase the audit trail'
SET ROLE p1_coord_demo;
DELETE FROM booking_audit WHERE audit_id = 1;                                -- permission denied
RESET ROLE;

\echo '--- Privilege matrix (information_schema)'
SELECT grantee, table_name, string_agg(privilege_type, ',' ORDER BY privilege_type) AS privileges
FROM information_schema.role_table_grants
WHERE grantee LIKE 'p1_%' GROUP BY grantee, table_name ORDER BY grantee, table_name;

-- ---------------------------------------------------------------- 5. SQL-injection: vulnerable vs safe dynamic SQL
-- UNSAFE: concatenates user input into the SQL text
CREATE OR REPLACE FUNCTION fn_search_resources_unsafe(p_keyword TEXT)
RETURNS TABLE (resource_code VARCHAR, resource_name VARCHAR) LANGUAGE plpgsql AS $$
BEGIN
    RETURN QUERY EXECUTE
      'SELECT resource_code, resource_name FROM resource WHERE status = ''ACTIVE'' AND resource_name ILIKE ''%' || p_keyword || '%''';
END $$;

-- SAFE: the value is passed as a bind parameter ($1) – it can never become SQL code
CREATE OR REPLACE FUNCTION fn_search_resources_safe(p_keyword TEXT)
RETURNS TABLE (resource_code VARCHAR, resource_name VARCHAR) LANGUAGE plpgsql AS $$
BEGIN
    RETURN QUERY EXECUTE
      'SELECT resource_code, resource_name FROM resource WHERE status = ''ACTIVE'' AND resource_name ILIKE ''%'' || $1 || ''%'''
      USING p_keyword;
END $$;

\echo '--- Normal search for "projector"'
SELECT * FROM fn_search_resources_safe('projector');
\echo '--- Injection payload against the UNSAFE function: returns RETIRED / hidden rows too'
SELECT * FROM fn_search_resources_unsafe($$' OR 1=1 --$$);
\echo '--- Same payload against the SAFE function: treated as plain text -> 0 rows'
SELECT * FROM fn_search_resources_safe($$' OR 1=1 --$$);

\echo '--- Prepared statement (server-side) – parameters are typed, never parsed as SQL'
PREPARE find_user_bookings(TEXT) AS
  SELECT b.booking_ref, b.status FROM booking b JOIN app_user u USING (user_id) WHERE u.univ_id = $1 LIMIT 3;
EXECUTE find_user_bookings('F0056');
EXECUTE find_user_bookings($$' OR 1=1 --$$);   -- 0 rows
DEALLOCATE find_user_bookings;

REVOKE ALL ON FUNCTION fn_search_resources_unsafe(TEXT) FROM PUBLIC;   -- never expose the unsafe version
GRANT EXECUTE ON FUNCTION fn_search_resources_safe(TEXT) TO p1_student;
