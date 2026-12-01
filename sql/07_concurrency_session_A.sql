-- =====================================================================
-- PROJECT 1 : Concurrency demo – SESSION A        (run together with SESSION B)
-- Automatic:  run_all.sh starts A, waits 1 s, then starts B.
-- Manual:     open two psql windows and paste the numbered steps in the order
--             shown in the timeline column (A1, B1, A2, ...). Remove pg_sleep calls.
-- Isolation level: READ COMMITTED (PostgreSQL default) + explicit row locks.
-- =====================================================================
\pset pager off
-- A0 clean previous runs
DELETE FROM booking_audit WHERE booking_id IN (SELECT booking_id FROM booking WHERE purpose LIKE 'CC-DEMO%');
DELETE FROM booking WHERE purpose LIKE 'CC-DEMO%';
SELECT user_id AS fac FROM app_user WHERE user_role = 'FACULTY' ORDER BY user_id LIMIT 1 \gset

\echo '==== PART 1: two users request LAB-306 for overlapping slots at the same moment ===='
-- t=0s  A1
BEGIN;
SHOW transaction_isolation;
CALL sp_create_booking(:fac, ARRAY['LAB-306'], (CURRENT_DATE + 46) + TIME '10:00', (CURRENT_DATE + 46) + TIME '12:00',
                       'CC-DEMO session A', 30, NULL, NULL);
\echo 'A: booking inserted, row lock on LAB-306 held. Sleeping 5 s before COMMIT (B is now blocked)...'
SELECT pg_sleep(5);
-- t=5s  A2
COMMIT;
\echo 'A: COMMITTED at'
SELECT clock_timestamp();

\echo '==== PART 2: classic DEADLOCK when two transactions lock rows in opposite order ===='
-- t=5s  A3  (lock LAB-306 first ...)
BEGIN;
SELECT resource_code FROM resource WHERE resource_code = 'LAB-306' FOR UPDATE;
SELECT pg_sleep(3);
-- t=8s  A4  (... then PRJ-002, which B already holds -> waits)
SELECT resource_code FROM resource WHERE resource_code = 'PRJ-002' FOR UPDATE;
\echo 'A: part 2 finished. If "deadlock detected" is printed above, A was the victim; otherwise B was.'
ROLLBACK;

\echo '==== PART 3: same two resources through sp_create_booking – ordered locking, NO deadlock ===='
SELECT pg_sleep(1);
-- t=12s A5
BEGIN;
CALL sp_create_booking(:fac, ARRAY['LAB-306','PRJ-002'], (CURRENT_DATE + 47) + TIME '09:00', (CURRENT_DATE + 47) + TIME '11:00',
                       'CC-DEMO ordered A', 30, NULL, NULL);
SELECT pg_sleep(3);
COMMIT;
\echo 'A: final state of demo bookings'
SELECT booking_ref, purpose, status, start_ts, end_ts FROM booking WHERE purpose LIKE 'CC-DEMO%' ORDER BY booking_id;
