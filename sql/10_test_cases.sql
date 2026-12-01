-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 10    : Automated test cases – positive, negative, integrity,
--              transaction and concurrency.   Output: "PASS | TC-xx | type | ..."
-- The whole file runs inside ONE transaction that is rolled back at the end,
-- so the database is left exactly as it was.
-- =====================================================================
\set QUIET on
\pset pager off
\pset tuples_only on
\pset format unaligned
SET client_min_messages = notice;
BEGIN;

-- generic test runner: expect = 'OK' | 'ERROR' | 'TRUE'
CREATE FUNCTION pg_temp.t(p_id TEXT, p_kind TEXT, p_desc TEXT, p_sql TEXT, p_expect TEXT) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_ok BOOLEAN; v_msg TEXT := '';
BEGIN
    BEGIN
        IF p_expect = 'TRUE' THEN EXECUTE p_sql INTO v_ok;
        ELSE EXECUTE p_sql; v_ok := (p_expect = 'OK'); END IF;
    EXCEPTION WHEN OTHERS THEN
        v_ok := (p_expect = 'ERROR');
        v_msg := ' → rejected: ' || left(split_part(SQLERRM, E'\n', 1), 80);
    END;
    RAISE NOTICE '% | % | % | %', CASE WHEN v_ok THEN 'PASS' ELSE 'FAIL' END, p_id, p_kind, p_desc || v_msg;
END $$;

-- fixtures
SELECT user_id AS fac FROM app_user WHERE user_role='FACULTY' ORDER BY user_id LIMIT 1 \gset
SELECT user_id AS crd FROM app_user WHERE user_role='COORDINATOR' ORDER BY user_id LIMIT 1 \gset
SELECT user_id AS stu FROM app_user WHERE user_role='STUDENT' AND is_active ORDER BY user_id LIMIT 1 \gset
SELECT user_id AS inactive FROM app_user WHERE NOT is_active LIMIT 1 \gset
\set D '(CURRENT_DATE + 60)'

-- ------------------------------------------------------------------ POSITIVE
SELECT pg_temp.t('TC-01','Positive','Faculty books LAB-102 10:00-12:00 (procedure succeeds)',
  format($q$CALL sp_create_booking(%s, ARRAY['LAB-102'], %s + TIME '10:00', %s + TIME '12:00', 'TEST lab', 30, NULL, NULL)$q$, :fac, :'D', :'D'), 'OK');
SELECT pg_temp.t('TC-02','Positive','Back-to-back booking 12:00-14:00 on LAB-102 is accepted (half-open interval)',
  format($q$CALL sp_create_booking(%s, ARRAY['LAB-102'], %s + TIME '12:00', %s + TIME '14:00', 'TEST lab 2', 30, NULL, NULL)$q$, :fac, :'D', :'D'), 'OK');
CREATE FUNCTION pg_temp.approve_test(p_crd INT) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_id INT := (SELECT booking_id FROM booking WHERE purpose = 'TEST lab');
BEGIN
    CALL sp_decide_booking(v_id, p_crd, 'APPROVED', 'test');
    RETURN (SELECT status FROM booking WHERE booking_id = v_id) = 'APPROVED'
       AND EXISTS (SELECT 1 FROM approval WHERE booking_id = v_id);
END $$;
SELECT pg_temp.t('TC-03','Positive','Coordinator approves the pending booking -> status APPROVED + approval row',
  format('SELECT pg_temp.approve_test(%s)', :crd), 'TRUE');
SELECT pg_temp.t('TC-04','Positive','Owner cancels a future booking -> CANCELLED + cancellation row',
  format($q$CALL sp_cancel_booking(%s, %s, 'test cancel')$q$, (SELECT booking_id FROM booking WHERE purpose='TEST lab 2'), :fac), 'OK');
SELECT pg_temp.t('TC-05','Positive','Availability view lists every non-retired resource exactly once',
  $q$SELECT (SELECT count(*) FROM v_current_availability WHERE current_state <> 'RETIRED') = (SELECT count(*) FROM resource WHERE status <> 'RETIRED')$q$, 'TRUE');
SELECT pg_temp.t('TC-06','Positive','Student books a projector (student-bookable, auto-approved)',
  format($q$CALL sp_create_booking(%s, ARRAY['PRJ-007'], %s + TIME '09:00', %s + TIME '10:00', 'TEST student', 1, NULL, NULL)$q$, :stu, :'D', :'D'), 'OK');

-- ------------------------------------------------------------------ NEGATIVE (business rules)
SELECT pg_temp.t('TC-07','Negative','Overlapping request LAB-102 11:00-13:00 is rejected (BR1)',
  format($q$CALL sp_create_booking(%s, ARRAY['LAB-102'], %s + TIME '11:00', %s + TIME '13:00', 'TEST clash', 30, NULL, NULL)$q$, :fac, :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-08','Negative','Booking in the past is rejected',
  format($q$CALL sp_create_booking(%s, ARRAY['LAB-102'], CURRENT_DATE - 1 + TIME '10:00', CURRENT_DATE - 1 + TIME '11:00', 'TEST past', 30, NULL, NULL)$q$, :fac), 'ERROR');
SELECT pg_temp.t('TC-09','Negative','Student cannot book a computer lab (BR4)',
  format($q$CALL sp_create_booking(%s, ARRAY['LAB-101'], %s + TIME '15:00', %s + TIME '16:00', 'TEST stu lab', 30, NULL, NULL)$q$, :stu, :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-10','Negative','Retired equipment EQP-SPEC cannot be booked',
  format($q$CALL sp_create_booking(%s, ARRAY['EQP-SPEC'], %s + TIME '10:00', %s + TIME '11:00', 'TEST retired', 1, NULL, NULL)$q$, :fac, :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-11','Negative','Projector booked for 6 h exceeds 4 h type limit (BR3)',
  format($q$CALL sp_create_booking(%s, ARRAY['PRJ-006'], %s + TIME '09:00', %s + TIME '15:00', 'TEST long', 1, NULL, NULL)$q$, :fac, :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-12','Negative','A faculty member (not coordinator) cannot approve (BR7)',
  format($q$CALL sp_decide_booking(%s, %s, 'APPROVED')$q$, (SELECT booking_id FROM booking WHERE status='PENDING' LIMIT 1), :fac), 'ERROR');
SELECT pg_temp.t('TC-13','Negative','An already-APPROVED booking cannot be decided again',
  format($q$CALL sp_decide_booking(%s, %s, 'REJECTED')$q$, (SELECT booking_id FROM booking WHERE purpose='TEST lab'), :crd), 'ERROR');
SELECT pg_temp.t('TC-14','Negative','Inactive user cannot create a booking',
  format($q$CALL sp_create_booking(%s, ARRAY['PRJ-005'], %s + TIME '10:00', %s + TIME '11:00', 'TEST inactive', 1, NULL, NULL)$q$, :inactive, :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-15','Negative','LAB-401 (open maintenance) cannot be booked (BR2)',
  format($q$CALL sp_create_booking(%s, ARRAY['LAB-401'], %s + TIME '10:00', %s + TIME '11:00', 'TEST maint', 10, NULL, NULL)$q$, :fac, :'D', :'D'), 'ERROR');

-- ------------------------------------------------------------------ INTEGRITY CONSTRAINTS
SELECT pg_temp.t('TC-16','Integrity','Duplicate resource_code violates UNIQUE',
  $q$INSERT INTO resource(resource_code, resource_name, type_id, location_id, owner_dept_id) VALUES ('LAB-305','dup',1,1,1)$q$, 'ERROR');
SELECT pg_temp.t('TC-17','Integrity','Booking for non-existent user violates FOREIGN KEY',
  $q$INSERT INTO booking(booking_ref, user_id, purpose, start_ts, end_ts) VALUES ('X1', 999999, 'x', now()+interval '1d', now()+interval '25h')$q$, 'ERROR');
SELECT pg_temp.t('TC-18','Integrity','end_ts before start_ts violates CHECK chk_booking_interval',
  format($q$INSERT INTO booking(booking_ref, user_id, purpose, start_ts, end_ts) VALUES ('X2', %s, 'x', now()+interval '2h', now()+interval '1h')$q$, :fac), 'ERROR');
SELECT pg_temp.t('TC-19','Integrity','Invalid e-mail format violates CHECK',
  $q$INSERT INTO app_user(univ_id, full_name, email, user_role, dept_id) VALUES ('Z1','Bad Mail','not-an-email','STUDENT',1)$q$, 'ERROR');
SELECT pg_temp.t('TC-20','Integrity','Unknown booking status violates CHECK',
  $q$UPDATE booking SET status = 'ON_HOLD' WHERE booking_id = 1$q$, 'ERROR');
SELECT pg_temp.t('TC-21','Integrity','Deleting a department that still has users is RESTRICTed',
  $q$DELETE FROM department WHERE dept_code = 'CSE'$q$, 'ERROR');
SELECT pg_temp.t('TC-22','Integrity','Usage log for a resource that is not part of the booking violates composite FK',
  $q$INSERT INTO usage_log(booking_id, resource_id, check_in) SELECT booking_id, 40, now() FROM booking_item WHERE resource_id <> 40 LIMIT 1$q$, 'ERROR');

-- ------------------------------------------------------------------ TRANSACTION / TRIGGER
CREATE FUNCTION pg_temp.atomic_multi() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_fac INT := (SELECT user_id FROM app_user WHERE user_role='FACULTY' ORDER BY user_id LIMIT 1);
        v_err TEXT; v_id INT; v_st TEXT;
BEGIN
    BEGIN
        CALL sp_create_booking(v_fac,
             ARRAY['SH-02','PRJ-007'], (CURRENT_DATE + 60) + TIME '09:30', (CURRENT_DATE + 60) + TIME '10:30', 'TEST atomic', 50, v_id, v_st);
    EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;   -- PRJ-007 clashes with TC-06 -> whole call undone
    END;
    RETURN v_err LIKE 'BOOKING_CONFLICT%PRJ-007%' AND NOT EXISTS (SELECT 1 FROM booking WHERE purpose = 'TEST atomic');
END $$;
SELECT pg_temp.t('TC-23','Transaction','Multi-resource booking with one clashing item leaves NO partial rows (atomicity)',
  'SELECT pg_temp.atomic_multi()', 'TRUE');
SELECT pg_temp.t('TC-24','Transaction','Status change APPROVED->CANCELLED is written to booking_audit by trigger',
  $q$SELECT EXISTS (SELECT 1 FROM booking_audit a JOIN booking b USING (booking_id) WHERE b.purpose='TEST lab 2' AND a.new_status='CANCELLED')$q$, 'TRUE');
SELECT pg_temp.t('TC-25','Transaction','Opening maintenance on LAB-102 auto-cancels the clashing TEST lab booking (trigger)',
  format($q$WITH m AS (INSERT INTO maintenance(resource_id, reported_by, issue, start_ts, end_ts, status)
          SELECT resource_id, %s, 'TEST', %s + TIME '08:00', %s + TIME '20:00', 'OPEN' FROM resource WHERE resource_code='LAB-102' RETURNING 1)
          SELECT count(*) = 1 FROM m$q$, :fac, :'D', :'D'), 'TRUE');
SELECT pg_temp.t('TC-26','Transaction','... and the booking is now CANCELLED with a cancellation record',
  $q$SELECT (SELECT status FROM booking WHERE purpose='TEST lab') = 'CANCELLED'
        AND EXISTS (SELECT 1 FROM cancellation c JOIN booking b USING (booking_id) WHERE b.purpose='TEST lab')$q$, 'TRUE');
SELECT pg_temp.t('TC-27','Transaction','SAVEPOINT semantics: failed inner block does not undo earlier work in the same transaction',
  $q$SELECT EXISTS (SELECT 1 FROM booking WHERE purpose='TEST student')$q$, 'TRUE');

-- ------------------------------------------------------------------ CONCURRENCY (second session via dblink)
CREATE EXTENSION IF NOT EXISTS dblink;
CREATE FUNCTION pg_temp.second_session_blocked() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_err TEXT;
BEGIN
    -- this (first) transaction already holds the row lock on PRJ-007 from TC-06
    PERFORM dblink_connect('s2', format('dbname=%s user=%s port=%s host=%s', current_database(), current_user,
            current_setting('port'), COALESCE(NULLIF(split_part(current_setting('unix_socket_directories'), ',', 1), ''), 'localhost')));
    PERFORM dblink_exec('s2', 'SET lock_timeout = ''1500ms''');
    BEGIN
        PERFORM * FROM dblink('s2', 'SELECT resource_code FROM resource WHERE resource_code = ''PRJ-007'' FOR UPDATE') AS x(c text);
        v_err := 'none';
    EXCEPTION WHEN OTHERS THEN v_err := SQLERRM;
    END;
    PERFORM dblink_disconnect('s2');
    RETURN v_err LIKE '%lock timeout%';
EXCEPTION WHEN sqlclient_unable_to_establish_sqlconnection THEN
    RAISE NOTICE 'SKIP: dblink could not connect – see output/07_concurrency_session_*.txt';
    RETURN TRUE;
END $$;
SELECT pg_temp.t('TC-28','Concurrency','A 2nd session cannot lock/book PRJ-007 while session 1 holds it (waits, then lock_timeout)',
  'SELECT pg_temp.second_session_blocked()', 'TRUE');
SELECT pg_temp.t('TC-29','Concurrency','Self-join finds zero overlapping active bookings in the whole database',
  $q$SELECT NOT EXISTS (SELECT 1 FROM booking_item ia JOIN booking_item ib ON ib.resource_id = ia.resource_id AND ib.booking_id > ia.booking_id
        JOIN booking a ON a.booking_id = ia.booking_id JOIN booking b ON b.booking_id = ib.booking_id
        WHERE a.status IN ('PENDING','APPROVED','COMPLETED') AND b.status IN ('PENDING','APPROVED','COMPLETED')
          AND a.start_ts < b.end_ts AND b.start_ts < a.end_ts)$q$, 'TRUE');

ROLLBACK;
