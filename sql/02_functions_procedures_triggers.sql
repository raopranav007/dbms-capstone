-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 02    : Functions, stored procedures, cursor and triggers  (CO3)
-- =====================================================================
-- Business rules enforced here
--  BR1  A resource cannot have two active (PENDING/APPROVED/COMPLETED) bookings
--       whose half-open intervals overlap.                 -> trg_booking_item_conflict
--  BR2  A resource cannot be booked during a maintenance window.  -> same trigger
--  BR3  A booking cannot exceed the resource type's max_booking_hours.
--  BR4  Students may only book types marked student_bookable.  -> sp_create_booking
--  BR5  Every status change is audited.                     -> trg_booking_status_audit
--  BR6  Opening maintenance marks the resource UNDER_MAINTENANCE and cancels
--       clashing future bookings; closing it re-activates the resource.
--                                                           -> trg_maintenance_sync
--  BR7  Only COORDINATOR / ADMIN users may approve or reject.  -> sp_decide_booking
-- Concurrency: every code path that checks for a clash first takes a row lock
-- (SELECT ... FOR UPDATE) on the RESOURCE row. Two sessions trying to book the
-- same resource are therefore serialised; the second one re-checks AFTER the
-- first commits and sees its booking -> no double allocation, no lost update.
-- Locks are always taken in ascending resource_id order to avoid deadlocks.
-- =====================================================================

-- ------------------------------------------------------------------ FUNCTION 1
-- Number of active bookings / maintenance windows that clash with an interval
CREATE OR REPLACE FUNCTION fn_conflict_count(p_resource_id INT, p_start TIMESTAMP, p_end TIMESTAMP,
                                             p_exclude_booking INT DEFAULT NULL)
RETURNS INT LANGUAGE sql STABLE AS $$
    SELECT (SELECT count(*)::int
              FROM booking_item bi JOIN booking b ON b.booking_id = bi.booking_id
             WHERE bi.resource_id = p_resource_id
               AND b.status IN ('PENDING','APPROVED','COMPLETED')
               AND b.booking_id IS DISTINCT FROM p_exclude_booking
               AND b.start_ts < p_end AND p_start < b.end_ts)          -- interval overlap test
         + (SELECT count(*)::int
              FROM maintenance m
             WHERE m.resource_id = p_resource_id
               AND m.start_ts < p_end AND p_start < COALESCE(m.end_ts, 'infinity'::timestamp));
$$;

-- ------------------------------------------------------------------ FUNCTION 2
CREATE OR REPLACE FUNCTION fn_is_resource_available(p_resource_id INT, p_start TIMESTAMP, p_end TIMESTAMP)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM resource r WHERE r.resource_id = p_resource_id AND r.status <> 'RETIRED')
       AND fn_conflict_count(p_resource_id, p_start, p_end) = 0;
$$;

-- ------------------------------------------------------------------ FUNCTION 3
-- Utilisation % = booked hours / operating hours (08:00-20:00 = 12 h per day)
CREATE OR REPLACE FUNCTION fn_resource_utilization_pct(p_resource_id INT, p_from DATE, p_to DATE)
RETURNS NUMERIC LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_booked_hours NUMERIC;
    v_open_hours   NUMERIC := ((p_to - p_from) + 1) * 12;
BEGIN
    IF p_to < p_from THEN
        RAISE EXCEPTION 'p_to (%) must be on or after p_from (%)', p_to, p_from;
    END IF;
    SELECT COALESCE(SUM(EXTRACT(EPOCH FROM (LEAST(b.end_ts, p_to + 1) - GREATEST(b.start_ts, p_from::timestamp))) / 3600), 0)
      INTO v_booked_hours
      FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
     WHERE bi.resource_id = p_resource_id
       AND b.status IN ('APPROVED','COMPLETED')
       AND b.start_ts < p_to + 1 AND b.end_ts > p_from;
    RETURN ROUND(100 * v_booked_hours / v_open_hours, 2);
END $$;

-- ------------------------------------------------------------------ FUNCTION 4 (explicit CURSOR)
-- Month-wise utilisation report produced row-by-row with an explicit cursor.
CREATE OR REPLACE FUNCTION fn_monthly_utilization_report(p_month DATE)
RETURNS TABLE (resource_code VARCHAR, resource_name VARCHAR, bookings INT, booked_hours NUMERIC, utilization_pct NUMERIC)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    c_res CURSOR FOR SELECT r.resource_id, r.resource_code, r.resource_name
                       FROM resource r WHERE r.status <> 'RETIRED' ORDER BY r.resource_code;
    v_rec    RECORD;
    v_first  DATE := date_trunc('month', p_month)::date;
    v_last   DATE := (date_trunc('month', p_month) + INTERVAL '1 month - 1 day')::date;
BEGIN
    OPEN c_res;
    LOOP
        FETCH c_res INTO v_rec;
        EXIT WHEN NOT FOUND;
        resource_code := v_rec.resource_code;
        resource_name := v_rec.resource_name;
        SELECT count(*), COALESCE(round(SUM(EXTRACT(EPOCH FROM b.end_ts - b.start_ts))/3600, 1), 0)
          INTO bookings, booked_hours
          FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
         WHERE bi.resource_id = v_rec.resource_id
           AND b.status IN ('APPROVED','COMPLETED')
           AND b.start_ts >= v_first AND b.start_ts < v_last + 1;
        utilization_pct := fn_resource_utilization_pct(v_rec.resource_id, v_first, v_last);
        RETURN NEXT;
    END LOOP;
    CLOSE c_res;
END $$;

-- ================================================================== TRIGGERS
-- ------------------------------------------------------------------ TRIGGER 1 : clash prevention (BR1-BR3)
CREATE OR REPLACE FUNCTION trg_fn_booking_item_conflict() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_start  TIMESTAMP; v_end TIMESTAMP; v_status VARCHAR;
    v_res    resource%ROWTYPE;
    v_maxh   SMALLINT;
BEGIN
    -- 1) serialise competing requests for this resource (row lock held until COMMIT/ROLLBACK)
    SELECT * INTO v_res FROM resource WHERE resource_id = NEW.resource_id FOR UPDATE;
    IF v_res.status = 'RETIRED' THEN
        RAISE EXCEPTION 'Resource % is retired and cannot be booked', v_res.resource_code;
    END IF;

    SELECT start_ts, end_ts, status INTO v_start, v_end, v_status FROM booking WHERE booking_id = NEW.booking_id;
    IF v_status NOT IN ('PENDING','APPROVED','COMPLETED') THEN
        RETURN NEW;                                  -- historical rejected/cancelled rows need no check
    END IF;

    SELECT max_booking_hours INTO v_maxh FROM resource_type WHERE type_id = v_res.type_id;
    IF v_end - v_start > make_interval(hours => v_maxh) THEN
        RAISE EXCEPTION 'Booking of % exceeds the % hour limit for this resource type', v_res.resource_code, v_maxh;
    END IF;

    -- 2) re-check AFTER obtaining the lock
    IF fn_conflict_count(NEW.resource_id, v_start, v_end, NEW.booking_id) > 0 THEN
        RAISE EXCEPTION 'BOOKING_CONFLICT: % is already booked or under maintenance between % and %',
                        v_res.resource_code, v_start, v_end
              USING ERRCODE = 'P0001', HINT = 'Choose another slot; intervals are half-open [start, end).';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trg_booking_item_conflict
BEFORE INSERT OR UPDATE OF resource_id ON booking_item
FOR EACH ROW EXECUTE FUNCTION trg_fn_booking_item_conflict();

-- ------------------------------------------------------------------ TRIGGER 2 : reschedule / re-activation check
CREATE OR REPLACE FUNCTION trg_fn_booking_reschedule_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_res INT;
BEGIN
    IF NEW.status IN ('PENDING','APPROVED')
       AND (NEW.start_ts <> OLD.start_ts OR NEW.end_ts <> OLD.end_ts
            OR OLD.status IN ('REJECTED','CANCELLED')) THEN
        FOR v_res IN SELECT resource_id FROM booking_item WHERE booking_id = NEW.booking_id ORDER BY resource_id LOOP
            PERFORM 1 FROM resource WHERE resource_id = v_res FOR UPDATE;      -- ordered locking
            IF fn_conflict_count(v_res, NEW.start_ts, NEW.end_ts, NEW.booking_id) > 0 THEN
                RAISE EXCEPTION 'BOOKING_CONFLICT: cannot move booking % to % - %, resource % is busy',
                                NEW.booking_ref, NEW.start_ts, NEW.end_ts, v_res;
            END IF;
        END LOOP;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trg_booking_reschedule_check
BEFORE UPDATE OF start_ts, end_ts, status ON booking
FOR EACH ROW EXECUTE FUNCTION trg_fn_booking_reschedule_check();

-- ------------------------------------------------------------------ TRIGGER 3 : audit (BR5)
CREATE OR REPLACE FUNCTION trg_fn_booking_status_audit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO booking_audit(booking_id, old_status, new_status) VALUES (NEW.booking_id, NULL, NEW.status);
    ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO booking_audit(booking_id, old_status, new_status) VALUES (NEW.booking_id, OLD.status, NEW.status);
    END IF;
    RETURN NULL;   -- AFTER trigger
END $$;

CREATE TRIGGER trg_booking_status_audit
AFTER INSERT OR UPDATE OF status ON booking
FOR EACH ROW EXECUTE FUNCTION trg_fn_booking_status_audit();

-- ------------------------------------------------------------------ TRIGGER 4 : maintenance sync (BR6)
CREATE OR REPLACE FUNCTION trg_fn_maintenance_sync() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_b RECORD;
BEGIN
    IF NEW.status IN ('OPEN','IN_PROGRESS') THEN
        UPDATE resource SET status = 'UNDER_MAINTENANCE' WHERE resource_id = NEW.resource_id AND status = 'ACTIVE';
        -- cancel future bookings that clash with the downtime window
        FOR v_b IN SELECT b.booking_id FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
                    WHERE bi.resource_id = NEW.resource_id AND b.status IN ('PENDING','APPROVED')
                      AND b.start_ts < COALESCE(NEW.end_ts,'infinity'::timestamp) AND NEW.start_ts < b.end_ts
                    FOR UPDATE OF b LOOP
            UPDATE booking SET status = 'CANCELLED' WHERE booking_id = v_b.booking_id;
            INSERT INTO cancellation(booking_id, cancelled_by, reason)
            VALUES (v_b.booking_id, NEW.reported_by, 'Auto-cancelled: maintenance #' || NEW.maintenance_id)
            ON CONFLICT (booking_id) DO NOTHING;
        END LOOP;
    ELSIF NEW.status = 'CLOSED' THEN
        IF NOT EXISTS (SELECT 1 FROM maintenance WHERE resource_id = NEW.resource_id
                         AND status <> 'CLOSED' AND maintenance_id <> NEW.maintenance_id) THEN
            UPDATE resource SET status = 'ACTIVE' WHERE resource_id = NEW.resource_id AND status = 'UNDER_MAINTENANCE';
        END IF;
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER trg_maintenance_sync
AFTER INSERT OR UPDATE OF status, end_ts ON maintenance
FOR EACH ROW EXECUTE FUNCTION trg_fn_maintenance_sync();

-- ================================================================== PROCEDURES
-- ------------------------------------------------------------------ PROCEDURE 1 : create booking (atomic)
-- Creates the header + all items in ONE transaction (the caller's). If any item
-- clashes the trigger raises an exception and NOTHING is kept (atomicity).
CREATE OR REPLACE PROCEDURE sp_create_booking(
    p_user_id        INT,
    p_resource_codes TEXT[],
    p_start          TIMESTAMP,
    p_end            TIMESTAMP,
    p_purpose        TEXT,
    p_attendees      INT DEFAULT 1,
    INOUT p_booking_id INT DEFAULT NULL,
    INOUT p_status     TEXT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_role   VARCHAR; v_active BOOLEAN;
    v_res    RECORD;
    v_needs_approval BOOLEAN := FALSE;
    v_found  INT := 0;
BEGIN
    SELECT user_role, is_active INTO v_role, v_active FROM app_user WHERE user_id = p_user_id;
    IF NOT FOUND OR NOT v_active THEN
        RAISE EXCEPTION 'User % does not exist or is inactive', p_user_id;
    END IF;
    -- the application sets app.current_user_id after login; a caller may only book for himself/herself
    IF NULLIF(current_setting('app.current_user_id', true), '') IS NOT NULL
       AND current_setting('app.current_user_id', true)::int <> p_user_id THEN
        RAISE EXCEPTION 'Session user % may not create bookings for user %', current_setting('app.current_user_id', true), p_user_id;
    END IF;
    IF p_start < now() THEN
        RAISE EXCEPTION 'Cannot create a booking in the past (%).', p_start;
    END IF;

    -- lock all requested resources in a fixed order -> no deadlock between two multi-resource bookings
    FOR v_res IN SELECT r.resource_id, r.resource_code, r.capacity, t.requires_approval, t.student_bookable
                   FROM resource r JOIN resource_type t ON t.type_id = r.type_id
                  WHERE r.resource_code = ANY (p_resource_codes)
                  ORDER BY r.resource_id
                  FOR UPDATE OF r LOOP
        v_found := v_found + 1;
        IF v_role = 'STUDENT' AND NOT v_res.student_bookable THEN
            RAISE EXCEPTION 'Students are not allowed to book %', v_res.resource_code;
        END IF;
        v_needs_approval := v_needs_approval OR v_res.requires_approval;
    END LOOP;
    IF v_found <> cardinality(p_resource_codes) THEN
        RAISE EXCEPTION 'One or more resource codes are invalid: %', p_resource_codes;
    END IF;

    p_booking_id := nextval(pg_get_serial_sequence('booking','booking_id'));
    INSERT INTO booking(booking_id, booking_ref, user_id, purpose, attendees, start_ts, end_ts, status)
    VALUES (p_booking_id, 'BK' || to_char(p_start,'YYMMDD') || '-' || lpad(p_booking_id::text, 5, '0'),
            p_user_id, p_purpose, p_attendees, p_start, p_end, 'PENDING');

    INSERT INTO booking_item(booking_id, resource_id)
    SELECT p_booking_id, resource_id FROM resource WHERE resource_code = ANY (p_resource_codes) ORDER BY resource_id;

    IF NOT v_needs_approval THEN
        UPDATE booking SET status = 'APPROVED' WHERE booking_id = p_booking_id;   -- auto-approval policy
    END IF;
    SELECT status INTO p_status FROM booking WHERE booking_id = p_booking_id;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 2 : approve / reject (BR7)
CREATE OR REPLACE PROCEDURE sp_decide_booking(p_booking_id INT, p_approver_id INT, p_decision TEXT, p_remarks TEXT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_status VARCHAR; v_role VARCHAR;
BEGIN
    SELECT user_role INTO v_role FROM app_user WHERE user_id = p_approver_id;
    IF v_role IS NULL OR v_role NOT IN ('COORDINATOR','ADMIN') THEN
        RAISE EXCEPTION 'User % is not allowed to approve bookings', p_approver_id;
    END IF;
    IF p_decision NOT IN ('APPROVED','REJECTED') THEN
        RAISE EXCEPTION 'Decision must be APPROVED or REJECTED';
    END IF;
    SELECT status INTO v_status FROM booking WHERE booking_id = p_booking_id FOR UPDATE;   -- prevents two approvers racing
    IF v_status IS NULL THEN RAISE EXCEPTION 'Booking % not found', p_booking_id; END IF;
    IF v_status <> 'PENDING' THEN
        RAISE EXCEPTION 'Booking % is already % – only PENDING bookings can be decided', p_booking_id, v_status;
    END IF;
    INSERT INTO approval(booking_id, approver_id, decision, remarks) VALUES (p_booking_id, p_approver_id, p_decision, p_remarks);
    UPDATE booking SET status = p_decision WHERE booking_id = p_booking_id;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 3 : cancel
CREATE OR REPLACE PROCEDURE sp_cancel_booking(p_booking_id INT, p_user_id INT, p_reason TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_b booking%ROWTYPE; v_role VARCHAR;
BEGIN
    SELECT * INTO v_b FROM booking WHERE booking_id = p_booking_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Booking % not found', p_booking_id; END IF;
    SELECT user_role INTO v_role FROM app_user WHERE user_id = p_user_id;
    IF v_b.user_id <> p_user_id AND v_role NOT IN ('COORDINATOR','ADMIN') THEN
        RAISE EXCEPTION 'Only the owner or a coordinator/admin may cancel booking %', v_b.booking_ref;
    END IF;
    IF v_b.status NOT IN ('PENDING','APPROVED') THEN
        RAISE EXCEPTION 'Booking % is % and cannot be cancelled', v_b.booking_ref, v_b.status;
    END IF;
    IF v_b.start_ts <= now() THEN
        RAISE EXCEPTION 'Booking % has already started', v_b.booking_ref;
    END IF;
    UPDATE booking SET status = 'CANCELLED' WHERE booking_id = p_booking_id;
    INSERT INTO cancellation(booking_id, cancelled_by, reason) VALUES (p_booking_id, p_user_id, p_reason);
END $$;

-- ------------------------------------------------------------------ PROCEDURE 4 : reschedule
CREATE OR REPLACE PROCEDURE sp_reschedule_booking(p_booking_id INT, p_new_start TIMESTAMP, p_new_end TIMESTAMP)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    IF p_new_start < now() THEN RAISE EXCEPTION 'New start is in the past'; END IF;
    -- trg_booking_reschedule_check locks the resources and validates the new slot
    UPDATE booking SET start_ts = p_new_start, end_ts = p_new_end,
                       status = CASE WHEN status = 'APPROVED' THEN 'PENDING' ELSE status END   -- needs re-approval
     WHERE booking_id = p_booking_id AND status IN ('PENDING','APPROVED');
    IF NOT FOUND THEN RAISE EXCEPTION 'Booking % cannot be rescheduled', p_booking_id; END IF;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 5 : check-in / check-out
CREATE OR REPLACE PROCEDURE sp_record_usage(p_booking_id INT, p_resource_code TEXT, p_action TEXT, p_users INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_rid INT; v_status VARCHAR;
BEGIN
    SELECT resource_id INTO v_rid FROM resource WHERE resource_code = p_resource_code;
    SELECT status INTO v_status FROM booking WHERE booking_id = p_booking_id FOR UPDATE;
    IF v_status IS DISTINCT FROM 'APPROVED' THEN
        RAISE EXCEPTION 'Only APPROVED bookings can be checked in/out (booking is %)', v_status;
    END IF;
    IF p_action = 'IN' THEN
        INSERT INTO usage_log(booking_id, resource_id, check_in, actual_users) VALUES (p_booking_id, v_rid, now(), p_users);
    ELSIF p_action = 'OUT' THEN
        UPDATE usage_log SET check_out = now(), actual_users = COALESCE(p_users, actual_users)
         WHERE booking_id = p_booking_id AND resource_id = v_rid AND check_out IS NULL;
        IF NOT FOUND THEN RAISE EXCEPTION 'No open check-in for this booking/resource'; END IF;
        IF NOT EXISTS (SELECT 1 FROM booking_item bi LEFT JOIN usage_log u USING (booking_id, resource_id)
                        WHERE bi.booking_id = p_booking_id AND u.check_out IS NULL) THEN
            UPDATE booking SET status = 'COMPLETED' WHERE booking_id = p_booking_id;
        END IF;
    ELSE
        RAISE EXCEPTION 'p_action must be IN or OUT';
    END IF;
END $$;
