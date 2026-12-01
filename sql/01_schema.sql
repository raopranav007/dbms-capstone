-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 01    : DDL – schema, keys and integrity constraints   (CO1, CO2)
-- Target     : PostgreSQL 14+
-- =====================================================================
-- Design notes
--  * Every table is in 3NF; most are in BCNF (see report, section 7).
--  * BUILDING was split out of LOCATION to remove the transitive FD
--    room_code -> building_code -> building_name.
--  * BOOKING (header) and BOOKING_ITEM (lines) resolve the M:N relation
--    between BOOKING and RESOURCE: one booking may reserve several
--    resources (e.g. a seminar hall + projector + IoT kit).
--  * Time intervals are half-open [start_ts, end_ts): a booking that ends
--    at 12:00 does NOT overlap a booking that starts at 12:00.
-- =====================================================================

SET client_min_messages = warning;

DROP TABLE IF EXISTS booking_audit, usage_log, cancellation, approval, booking_item,
                     booking, maintenance, resource, resource_type, location, building,
                     app_user, department CASCADE;

-- ---------------------------------------------------------------- DEPARTMENT
CREATE TABLE department (
    dept_id      SERIAL PRIMARY KEY,
    dept_code    VARCHAR(10)  NOT NULL UNIQUE,
    dept_name    VARCHAR(80)  NOT NULL UNIQUE,
    hod_name     VARCHAR(80)
);
COMMENT ON TABLE department IS 'Academic / administrative department that owns users and resources.';

-- ---------------------------------------------------------------- APP_USER
CREATE TABLE app_user (
    user_id      SERIAL PRIMARY KEY,
    univ_id      VARCHAR(15)  NOT NULL UNIQUE,                 -- enrolment / employee number
    full_name    VARCHAR(80)  NOT NULL,
    email        VARCHAR(120) NOT NULL UNIQUE
                 CHECK (email ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'),
    phone        VARCHAR(15),
    user_role    VARCHAR(15)  NOT NULL
                 CHECK (user_role IN ('STUDENT','FACULTY','COORDINATOR','ADMIN','MAINTENANCE','MANAGEMENT')),
    dept_id      INT          NOT NULL REFERENCES department(dept_id) ON UPDATE CASCADE ON DELETE RESTRICT,
    is_active    BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at   TIMESTAMP    NOT NULL DEFAULT now()
);
COMMENT ON TABLE app_user IS 'Every person who can log in: students, faculty, coordinators, admins, maintenance staff, management.';
COMMENT ON COLUMN app_user.user_role IS 'Application role; mapped to database roles in 08_security_rbac.sql';

-- ---------------------------------------------------------------- BUILDING
CREATE TABLE building (
    building_id   SERIAL PRIMARY KEY,
    building_code VARCHAR(10) NOT NULL UNIQUE,
    building_name VARCHAR(80) NOT NULL,
    floors        SMALLINT    NOT NULL CHECK (floors BETWEEN 1 AND 30)
);
COMMENT ON TABLE building IS 'Campus building (split from LOCATION during normalisation).';

-- ---------------------------------------------------------------- LOCATION
CREATE TABLE location (
    location_id   SERIAL PRIMARY KEY,
    room_code     VARCHAR(15) NOT NULL UNIQUE,                  -- e.g. LAB-305
    building_id   INT         NOT NULL REFERENCES building(building_id) ON DELETE RESTRICT,
    floor_no      SMALLINT    NOT NULL CHECK (floor_no >= 0),
    location_type VARCHAR(20) NOT NULL
                  CHECK (location_type IN ('COMPUTER_LAB','SEMINAR_HALL','SMART_CLASSROOM','RESEARCH_LAB','STORE_ROOM','AUDITORIUM')),
    seating_capacity SMALLINT NOT NULL CHECK (seating_capacity >= 0)
);
COMMENT ON TABLE location IS 'Physical room: lab, classroom, seminar hall, store room.';

-- ---------------------------------------------------------------- RESOURCE_TYPE
CREATE TABLE resource_type (
    type_id            SERIAL PRIMARY KEY,
    type_name          VARCHAR(40) NOT NULL UNIQUE,
    requires_approval  BOOLEAN     NOT NULL DEFAULT TRUE,
    max_booking_hours  SMALLINT    NOT NULL DEFAULT 4 CHECK (max_booking_hours BETWEEN 1 AND 24),
    student_bookable   BOOLEAN     NOT NULL DEFAULT FALSE
);
COMMENT ON TABLE resource_type IS 'Category of resource and the booking policy that applies to it.';

-- ---------------------------------------------------------------- RESOURCE
CREATE TABLE resource (
    resource_id    SERIAL PRIMARY KEY,
    resource_code  VARCHAR(20) NOT NULL UNIQUE,                 -- e.g. LAB-305, PRJ-012
    resource_name  VARCHAR(80) NOT NULL,
    type_id        INT         NOT NULL REFERENCES resource_type(type_id),
    location_id    INT         NOT NULL REFERENCES location(location_id),
    owner_dept_id  INT         NOT NULL REFERENCES department(dept_id),
    capacity       SMALLINT    NOT NULL DEFAULT 1 CHECK (capacity >= 1),
    status         VARCHAR(20) NOT NULL DEFAULT 'ACTIVE'
                   CHECK (status IN ('ACTIVE','UNDER_MAINTENANCE','RETIRED')),
    purchase_date  DATE,
    specs          JSONB                                         -- semi-structured specs (CO4 bridge)
);
COMMENT ON TABLE resource IS 'Any bookable thing: a whole lab/hall or a movable item (projector, IoT kit, 3D printer).';

-- ---------------------------------------------------------------- BOOKING
CREATE TABLE booking (
    booking_id    SERIAL PRIMARY KEY,
    booking_ref   VARCHAR(20) NOT NULL UNIQUE,
    user_id       INT         NOT NULL REFERENCES app_user(user_id),
    purpose       VARCHAR(200) NOT NULL,
    attendees     SMALLINT    NOT NULL DEFAULT 1 CHECK (attendees >= 1),
    start_ts      TIMESTAMP   NOT NULL,
    end_ts        TIMESTAMP   NOT NULL,
    status        VARCHAR(12) NOT NULL DEFAULT 'PENDING'
                  CHECK (status IN ('PENDING','APPROVED','REJECTED','CANCELLED','COMPLETED')),
    created_at    TIMESTAMP   NOT NULL DEFAULT now(),
    CONSTRAINT chk_booking_interval CHECK (end_ts > start_ts),
    CONSTRAINT chk_booking_same_day CHECK (end_ts - start_ts <= INTERVAL '12 hours')
);
COMMENT ON TABLE booking IS 'Reservation header: who, when, why and the current workflow status.';

-- ---------------------------------------------------------------- BOOKING_ITEM (M:N)
CREATE TABLE booking_item (
    booking_id   INT NOT NULL REFERENCES booking(booking_id) ON DELETE CASCADE,
    resource_id  INT NOT NULL REFERENCES resource(resource_id),
    quantity     SMALLINT NOT NULL DEFAULT 1 CHECK (quantity >= 1),
    PRIMARY KEY (booking_id, resource_id)
);
COMMENT ON TABLE booking_item IS 'Associative entity: resources reserved by a booking (resolves BOOKING M:N RESOURCE).';

-- ---------------------------------------------------------------- APPROVAL
CREATE TABLE approval (
    approval_id  SERIAL PRIMARY KEY,
    booking_id   INT         NOT NULL UNIQUE REFERENCES booking(booking_id) ON DELETE CASCADE,
    approver_id  INT         NOT NULL REFERENCES app_user(user_id),
    decision     VARCHAR(10) NOT NULL CHECK (decision IN ('APPROVED','REJECTED')),
    remarks      VARCHAR(200),
    decided_at   TIMESTAMP   NOT NULL DEFAULT now()
);
COMMENT ON TABLE approval IS 'Approval decision (at most one per booking).';

-- ---------------------------------------------------------------- CANCELLATION
CREATE TABLE cancellation (
    cancellation_id SERIAL PRIMARY KEY,
    booking_id      INT          NOT NULL UNIQUE REFERENCES booking(booking_id) ON DELETE CASCADE,
    cancelled_by    INT          NOT NULL REFERENCES app_user(user_id),
    reason          VARCHAR(200) NOT NULL,
    cancelled_at    TIMESTAMP    NOT NULL DEFAULT now()
);
COMMENT ON TABLE cancellation IS 'Cancellation history (at most one per booking).';

-- ---------------------------------------------------------------- MAINTENANCE
CREATE TABLE maintenance (
    maintenance_id SERIAL PRIMARY KEY,
    resource_id    INT          NOT NULL REFERENCES resource(resource_id),
    reported_by    INT          NOT NULL REFERENCES app_user(user_id),
    assigned_to    INT          REFERENCES app_user(user_id),
    issue          VARCHAR(200) NOT NULL,
    start_ts       TIMESTAMP    NOT NULL,
    end_ts         TIMESTAMP,                                     -- NULL = still down
    status         VARCHAR(12)  NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','IN_PROGRESS','CLOSED')),
    cost           NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (cost >= 0),
    CONSTRAINT chk_maint_interval CHECK (end_ts IS NULL OR end_ts > start_ts),
    CONSTRAINT chk_maint_closed   CHECK (status <> 'CLOSED' OR end_ts IS NOT NULL)
);
COMMENT ON TABLE maintenance IS 'Downtime / repair windows; a resource cannot be booked during an open window.';

-- ---------------------------------------------------------------- USAGE_LOG
CREATE TABLE usage_log (
    usage_id     SERIAL PRIMARY KEY,
    booking_id   INT       NOT NULL REFERENCES booking(booking_id),
    resource_id  INT       NOT NULL REFERENCES resource(resource_id),
    check_in     TIMESTAMP NOT NULL,
    check_out    TIMESTAMP,
    actual_users SMALLINT  CHECK (actual_users >= 0),
    condition_ok BOOLEAN   NOT NULL DEFAULT TRUE,
    CONSTRAINT uq_usage UNIQUE (booking_id, resource_id),
    CONSTRAINT fk_usage_item FOREIGN KEY (booking_id, resource_id) REFERENCES booking_item(booking_id, resource_id),
    CONSTRAINT chk_usage_interval CHECK (check_out IS NULL OR check_out > check_in)
);
COMMENT ON TABLE usage_log IS 'Actual check-in / check-out of a booked resource.';

-- ---------------------------------------------------------------- BOOKING_AUDIT
CREATE TABLE booking_audit (
    audit_id    BIGSERIAL PRIMARY KEY,
    booking_id  INT         NOT NULL,
    old_status  VARCHAR(12),
    new_status  VARCHAR(12) NOT NULL,
    changed_by  TEXT        NOT NULL DEFAULT current_user,
    changed_at  TIMESTAMP   NOT NULL DEFAULT clock_timestamp()
);
COMMENT ON TABLE booking_audit IS 'Trigger-maintained audit trail of booking status changes.';
