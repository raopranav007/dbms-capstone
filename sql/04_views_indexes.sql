-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 04    : Views and indexes (with EXPLAIN before/after)       (CO2)
-- =====================================================================

-- ------------------------------------------------------------------ VIEWS
-- V1  Current availability of every resource (required by the brief)
CREATE OR REPLACE VIEW v_current_availability AS
SELECT r.resource_id, r.resource_code, r.resource_name, t.type_name, l.room_code AS location, b2.building_name,
       CASE
         WHEN r.status = 'RETIRED' THEN 'RETIRED'
         WHEN EXISTS (SELECT 1 FROM maintenance m WHERE m.resource_id = r.resource_id
                        AND m.start_ts <= now() AND now() < COALESCE(m.end_ts, 'infinity')) THEN 'UNDER_MAINTENANCE'
         WHEN cur.booking_ref IS NOT NULL THEN 'IN_USE'
         ELSE 'AVAILABLE'
       END                                          AS current_state,
       cur.booking_ref                              AS current_booking,
       cur.end_ts                                   AS busy_until,
       nxt.next_start                               AS next_booking_starts
FROM resource r
JOIN resource_type t ON t.type_id = r.type_id
JOIN location l      ON l.location_id = r.location_id
JOIN building b2     ON b2.building_id = l.building_id
LEFT JOIN LATERAL (SELECT b.booking_ref, b.end_ts
                     FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
                    WHERE bi.resource_id = r.resource_id AND b.status IN ('APPROVED','COMPLETED')
                      AND b.start_ts <= now() AND now() < b.end_ts
                    LIMIT 1) cur ON TRUE
LEFT JOIN LATERAL (SELECT min(b.start_ts) AS next_start
                     FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
                    WHERE bi.resource_id = r.resource_id AND b.status IN ('PENDING','APPROVED')
                      AND b.start_ts > now()) nxt ON TRUE;

-- V2  Denormalised booking report (one row per booked resource)
CREATE OR REPLACE VIEW v_booking_details AS
SELECT b.booking_id, b.booking_ref, b.status, b.start_ts, b.end_ts,
       ROUND(EXTRACT(EPOCH FROM b.end_ts - b.start_ts) / 3600, 2) AS hours,
       u.univ_id, u.full_name AS requested_by, u.user_role, d.dept_code AS requester_dept,
       r.resource_code, r.resource_name, t.type_name, l.room_code, b.purpose, b.attendees
FROM booking b
JOIN app_user u      ON u.user_id = b.user_id
JOIN department d    ON d.dept_id = u.dept_id
JOIN booking_item bi ON bi.booking_id = b.booking_id
JOIN resource r      ON r.resource_id = bi.resource_id
JOIN resource_type t ON t.type_id = r.type_id
JOIN location l      ON l.location_id = r.location_id;

-- V3  Approval queue for coordinators
CREATE OR REPLACE VIEW v_pending_approvals AS
SELECT b.booking_id, b.booking_ref, u.full_name AS requested_by, u.user_role, b.start_ts, b.end_ts, b.purpose,
       string_agg(r.resource_code, ', ' ORDER BY r.resource_code) AS resources,
       now() - b.created_at AS waiting_for
FROM booking b
JOIN app_user u ON u.user_id = b.user_id
JOIN booking_item bi ON bi.booking_id = b.booking_id
JOIN resource r ON r.resource_id = bi.resource_id
WHERE b.status = 'PENDING'
GROUP BY b.booking_id, u.full_name, u.user_role;

-- V4  Utilisation over the last 30 days
CREATE OR REPLACE VIEW v_resource_utilization_30d AS
SELECT r.resource_code, r.resource_name, t.type_name,
       fn_resource_utilization_pct(r.resource_id, CURRENT_DATE - 30, CURRENT_DATE - 1) AS utilization_pct
FROM resource r JOIN resource_type t ON t.type_id = r.type_id
WHERE r.status <> 'RETIRED';

-- V5  Student-safe view: hides other users' personal data (used for RBAC in file 08)
CREATE OR REPLACE VIEW v_public_schedule AS
SELECT r.resource_code, b.start_ts, b.end_ts, b.status
FROM booking b JOIN booking_item bi ON bi.booking_id = b.booking_id
JOIN resource r ON r.resource_id = bi.resource_id
WHERE b.status IN ('PENDING','APPROVED') AND b.end_ts > now();

-- ------------------------------------------------------------------ INDEXES
-- Query that the availability check runs thousands of times a day:
--   "all active bookings of resource X that overlap [s, e)"
ANALYZE;
\echo '---- EXPLAIN before indexes ----'
EXPLAIN (COSTS OFF)
SELECT b.booking_id FROM booking_item bi JOIN booking b ON b.booking_id = bi.booking_id
WHERE bi.resource_id = 4 AND b.status IN ('PENDING','APPROVED','COMPLETED')
  AND b.start_ts < now() + interval '2 hour' AND now() < b.end_ts;

-- I1  booking_item's PK is (booking_id, resource_id) – it cannot serve look-ups by resource_id.
CREATE INDEX idx_booking_item_resource ON booking_item (resource_id, booking_id);
-- I2  Partial index: only "live" bookings take part in clash checks, so index just those.
CREATE INDEX idx_booking_active_time ON booking (start_ts, end_ts)
       WHERE status IN ('PENDING','APPROVED','COMPLETED');
-- I3  "My bookings" page and per-user reports
CREATE INDEX idx_booking_user_start ON booking (user_id, start_ts DESC);
-- I4  Maintenance windows per resource
CREATE INDEX idx_maintenance_resource_time ON maintenance (resource_id, start_ts);
-- I5  GIN index for JSONB specs search (e.g. specs @> '{"gpus": 4}')
CREATE INDEX idx_resource_specs_gin ON resource USING gin (specs);
-- I6  Approval look-ups by approver (workload report)
CREATE INDEX idx_approval_approver ON approval (approver_id, decided_at);

ANALYZE;
\echo '---- EXPLAIN after indexes ----'
EXPLAIN (COSTS OFF)
SELECT b.booking_id FROM booking_item bi JOIN booking b ON b.booking_id = bi.booking_id
WHERE bi.resource_id = 4 AND b.status IN ('PENDING','APPROVED','COMPLETED')
  AND b.start_ts < now() + interval '2 hour' AND now() < b.end_ts;
-- NOTE: with only a few hundred rows PostgreSQL may still prefer a sequential scan
-- because the whole table fits in one or two pages. Run 05_queries.sql section Q20
-- (bulk-load demo) to see the planner switch to the index on a larger table.
