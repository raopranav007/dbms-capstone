-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 06    : Transaction scenarios – ACID, COMMIT, ROLLBACK, SAVEPOINT (CO3)
-- Run with:  psql -d <db> -f 06_transactions.sql
-- Lines that print ERROR are EXPECTED – they are the negative demonstrations.
-- All demo bookings use CURRENT_DATE + 45 (outside the seed data range) and
-- the purpose prefix 'DEMO:' so the script can be re-run safely.
-- =====================================================================
\pset pager off
\set demo_day '(CURRENT_DATE + 45)'

-- ---------------------------------------------------------------- clean-up of earlier runs
BEGIN;
DELETE FROM usage_log     WHERE booking_id IN (SELECT booking_id FROM booking WHERE purpose LIKE 'DEMO:%');
DELETE FROM booking_audit WHERE booking_id IN (SELECT booking_id FROM booking WHERE purpose LIKE 'DEMO:%');
DELETE FROM booking       WHERE purpose LIKE 'DEMO:%';                -- cascades to items/approval/cancellation
DELETE FROM maintenance   WHERE issue LIKE 'DEMO:%';
UPDATE resource SET status = 'ACTIVE' WHERE resource_code = 'RL-AI';
COMMIT;

SELECT user_id AS fac  FROM app_user WHERE user_role = 'FACULTY'     ORDER BY user_id LIMIT 1 \gset
SELECT user_id AS fac2 FROM app_user WHERE user_role = 'FACULTY'     ORDER BY user_id OFFSET 1 LIMIT 1 \gset
SELECT user_id AS crd  FROM app_user WHERE user_role = 'COORDINATOR' ORDER BY user_id LIMIT 1 \gset
SELECT user_id AS stu  FROM app_user WHERE user_role = 'STUDENT' AND is_active ORDER BY user_id LIMIT 1 \gset
SELECT user_id AS mnt  FROM app_user WHERE user_role = 'MAINTENANCE' ORDER BY user_id LIMIT 1 \gset

-- =====================================================================
\echo '#### T1  MANDATORY CHALLENGE – Lab-305 booked 10:00-12:00  (COMMIT)'
-- =====================================================================
BEGIN;
CALL sp_create_booking(:fac, ARRAY['LAB-305'], :demo_day + TIME '10:00', :demo_day + TIME '12:00',
                       'DEMO: DBMS lab – section A', 40, NULL, NULL);
SELECT booking_id AS b1 FROM booking WHERE purpose = 'DEMO: DBMS lab – section A' \gset
CALL sp_decide_booking(:b1, :crd, 'APPROVED', 'Approved for DBMS lab');
COMMIT;
SELECT booking_ref, status, start_ts, end_ts FROM booking WHERE booking_id = :b1;

-- =====================================================================
\echo '#### T2  Request 11:00-13:00 on Lab-305 overlaps -> REJECTED, transaction ROLLED BACK'
-- =====================================================================
BEGIN;
CALL sp_create_booking(:fac2, ARRAY['LAB-305'], :demo_day + TIME '11:00', :demo_day + TIME '13:00',
                       'DEMO: overlapping request', 30, NULL, NULL);        -- ERROR: BOOKING_CONFLICT
ROLLBACK;                                                                     -- transaction was aborted
SELECT count(*) AS overlapping_rows_saved FROM booking WHERE purpose = 'DEMO: overlapping request';   -- 0

-- =====================================================================
\echo '#### T3  Request 12:00-14:00 on Lab-305 touches but does not overlap -> ACCEPTED (COMMIT)'
-- =====================================================================
BEGIN;
CALL sp_create_booking(:fac2, ARRAY['LAB-305'], :demo_day + TIME '12:00', :demo_day + TIME '14:00',
                       'DEMO: DBMS lab – section B', 30, NULL, NULL);
COMMIT;
SELECT booking_ref, status, start_ts, end_ts FROM v_booking_details
 WHERE resource_code = 'LAB-305' AND start_ts::date = :demo_day ORDER BY start_ts;

-- =====================================================================
\echo '#### T4  ATOMICITY – multi-resource booking (SH-01 + PRJ-001) fails as a whole if one item clashes'
-- =====================================================================
BEGIN;   -- projector already taken 09:00-11:00
CALL sp_create_booking(:fac, ARRAY['PRJ-001'], :demo_day + TIME '09:00', :demo_day + TIME '11:00',
                       'DEMO: projector for class', 1, NULL, NULL);
COMMIT;
BEGIN;
CALL sp_create_booking(:fac2, ARRAY['SH-01','PRJ-001'], :demo_day + TIME '10:00', :demo_day + TIME '12:00',
                       'DEMO: seminar with projector', 120, NULL, NULL);   -- ERROR on PRJ-001
ROLLBACK;
SELECT 'SH-01 left free? ' || fn_is_resource_available((SELECT resource_id FROM resource WHERE resource_code='SH-01'),
                                                       :demo_day + TIME '10:00', :demo_day + TIME '12:00') AS atomicity_check;

-- =====================================================================
\echo '#### T5  SAVEPOINT – keep the first booking, undo only the failed step, try an alternative slot'
-- =====================================================================
BEGIN;
CALL sp_create_booking(:stu, ARRAY['IOT-001'], :demo_day + TIME '14:00', :demo_day + TIME '16:00',
                       'DEMO: IoT experiment part 1', 1, NULL, NULL);
SAVEPOINT before_second_kit;
CALL sp_create_booking(:stu, ARRAY['IOT-001'], :demo_day + TIME '15:00', :demo_day + TIME '17:00',
                       'DEMO: IoT experiment part 2', 1, NULL, NULL);           -- ERROR: overlaps part 1
ROLLBACK TO SAVEPOINT before_second_kit;                                          -- part 1 survives
CALL sp_create_booking(:stu, ARRAY['IOT-002'], :demo_day + TIME '15:00', :demo_day + TIME '17:00',
                       'DEMO: IoT experiment part 2', 1, NULL, NULL);           -- alternative kit
RELEASE SAVEPOINT before_second_kit;
COMMIT;
SELECT booking_ref, resource_code, start_ts, end_ts, status FROM v_booking_details
 WHERE purpose LIKE 'DEMO: IoT%' ORDER BY start_ts;

-- =====================================================================
\echo '#### T6  Cancellation + audit trail (procedure + trigger inside one transaction)'
-- =====================================================================
SELECT booking_id AS b3 FROM booking WHERE purpose = 'DEMO: DBMS lab – section B' \gset
BEGIN;
CALL sp_cancel_booking(:b3, :fac2, 'Merged with section A');
COMMIT;
SELECT b.booking_ref, a.old_status, a.new_status, a.changed_by, a.changed_at
FROM booking_audit a JOIN booking b USING (booking_id) WHERE b.purpose LIKE 'DEMO: DBMS lab%' ORDER BY a.audit_id;

-- =====================================================================
\echo '#### T7  Trigger-driven consistency – opening maintenance auto-cancels clashing bookings'
-- =====================================================================
BEGIN;
CALL sp_create_booking(:fac, ARRAY['RL-AI'], :demo_day + TIME '09:00', :demo_day + TIME '13:00',
                       'DEMO: AI research group', 10, NULL, NULL);
INSERT INTO maintenance(resource_id, reported_by, assigned_to, issue, start_ts, end_ts, status)
SELECT resource_id, :fac, :mnt, 'DEMO: emergency UPS failure', :demo_day + TIME '08:00', :demo_day + TIME '18:00', 'OPEN'
FROM resource WHERE resource_code = 'RL-AI';
SELECT resource_code, status FROM resource WHERE resource_code = 'RL-AI';                     -- UNDER_MAINTENANCE
SELECT booking_ref, status FROM booking WHERE purpose = 'DEMO: AI research group';            -- CANCELLED
UPDATE maintenance SET status = 'CLOSED' WHERE issue = 'DEMO: emergency UPS failure';
SELECT resource_code, status FROM resource WHERE resource_code = 'RL-AI';                     -- ACTIVE again
COMMIT;

-- =====================================================================
\echo '#### T8  Durability check – everything committed above is visible to a NEW transaction'
-- =====================================================================
SELECT purpose, status FROM booking WHERE purpose LIKE 'DEMO:%' ORDER BY booking_id;
