-- =====================================================================
-- PROJECT 1 : Concurrency demo – SESSION B        (start ~1 s after SESSION A)
-- =====================================================================
\pset pager off
SELECT user_id AS fac2 FROM app_user WHERE user_role = 'FACULTY' ORDER BY user_id OFFSET 1 LIMIT 1 \gset

\echo '==== PART 1 ===='
-- t=1s  B1  – BLOCKS here: sp_create_booking needs the row lock on LAB-306 that A holds
BEGIN;
SELECT clock_timestamp() AS b_started_waiting;
CALL sp_create_booking(:fac2, ARRAY['LAB-306'], (CURRENT_DATE + 46) + TIME '11:00', (CURRENT_DATE + 46) + TIME '13:00',
                       'CC-DEMO session B', 25, NULL, NULL);
-- t=5s  B2  – A committed; B re-checks, SEES A's row, and raises BOOKING_CONFLICT.
--             Without the lock both sessions would have seen "no clash" and both
--             inserted -> double allocation (a write-skew / lost-update anomaly).
ROLLBACK;
SELECT clock_timestamp() AS b_finished;

\echo '==== PART 2 ===='
SELECT pg_sleep(0.5);
-- t=6s  B3  (lock PRJ-002 first ...)
BEGIN;
SELECT resource_code FROM resource WHERE resource_code = 'PRJ-002' FOR UPDATE;
SELECT pg_sleep(3);
-- t=9s  B4  (... then LAB-306 held by A -> cycle -> PostgreSQL aborts one transaction after deadlock_timeout)
SELECT resource_code FROM resource WHERE resource_code = 'LAB-306' FOR UPDATE;
ROLLBACK;

\echo '==== PART 3 ===='
SELECT pg_sleep(2);
-- t=13s B5  – opposite order in the ARRAY, but the procedure always locks by ascending resource_id,
--             so B simply waits for A, then fails cleanly on the clash (no deadlock).
BEGIN;
CALL sp_create_booking(:fac2, ARRAY['PRJ-002','LAB-306'], (CURRENT_DATE + 47) + TIME '10:00', (CURRENT_DATE + 47) + TIME '12:00',
                       'CC-DEMO ordered B', 25, NULL, NULL);
ROLLBACK;
