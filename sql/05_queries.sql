-- =====================================================================
-- PROJECT 1 : Smart Campus Resource & Lab Booking System
-- File 05    : Complex SQL query set                                (CO2)
-- Covers: INNER/LEFT/RIGHT/FULL/SELF/CROSS joins, scalar/correlated/EXISTS
-- subqueries, UNION/INTERSECT/EXCEPT, GROUP BY/HAVING/ROLLUP, window
-- functions (RANK, DENSE_RANK, ROW_NUMBER, LAG, NTILE, running SUM),
-- CTEs (plain + recursive), views, EXPLAIN ANALYZE.
-- =====================================================================
\pset pager off
\pset null '—'

\echo '== Q1  Resources AVAILABLE for a requested interval (tomorrow 10:00-12:00), with type & location'
SELECT r.resource_code, r.resource_name, t.type_name, l.room_code, r.capacity
FROM resource r
JOIN resource_type t ON t.type_id = r.type_id
JOIN location l      ON l.location_id = r.location_id
WHERE r.status = 'ACTIVE'
  AND NOT EXISTS (SELECT 1 FROM booking_item bi JOIN booking b ON b.booking_id = bi.booking_id
                   WHERE bi.resource_id = r.resource_id
                     AND b.status IN ('PENDING','APPROVED')
                     AND b.start_ts < (CURRENT_DATE + 1) + TIME '12:00'
                     AND (CURRENT_DATE + 1) + TIME '10:00' < b.end_ts)
ORDER BY t.type_name, r.resource_code;

\echo '== Q2  Same question using the function fn_is_resource_available (computer labs with >= 40 seats)'
SELECT r.resource_code, r.capacity
FROM resource r JOIN resource_type t USING (type_id)
WHERE t.type_name = 'Computer Lab' AND r.capacity >= 40
  AND fn_is_resource_available(r.resource_id, (CURRENT_DATE + 1) + TIME '10:00', (CURRENT_DATE + 1) + TIME '12:00');

\echo '== Q3  SELF-JOIN: detect any overlapping active bookings on the same resource (should return 0 rows)'
SELECT r.resource_code, a.booking_ref AS booking_a, b.booking_ref AS booking_b,
       a.start_ts AS a_start, a.end_ts AS a_end, b.start_ts AS b_start, b.end_ts AS b_end
FROM booking_item ia
JOIN booking_item ib ON ib.resource_id = ia.resource_id AND ib.booking_id > ia.booking_id
JOIN booking a ON a.booking_id = ia.booking_id
JOIN booking b ON b.booking_id = ib.booking_id
JOIN resource r ON r.resource_id = ia.resource_id
WHERE a.status IN ('PENDING','APPROVED','COMPLETED') AND b.status IN ('PENDING','APPROVED','COMPLETED')
  AND a.start_ts < b.end_ts AND b.start_ts < a.end_ts;

\echo '== Q4  SELF-JOIN: back-to-back bookings (one ends exactly when the next begins) – allowed by half-open intervals'
SELECT r.resource_code, a.booking_ref, a.end_ts AS ends, b.booking_ref AS next_ref, b.start_ts AS starts
FROM booking_item ia JOIN booking a ON a.booking_id = ia.booking_id
JOIN booking_item ib ON ib.resource_id = ia.resource_id
JOIN booking b ON b.booking_id = ib.booking_id AND b.start_ts = a.end_ts
JOIN resource r ON r.resource_id = ia.resource_id
WHERE a.status <> 'CANCELLED' AND b.status <> 'CANCELLED'
ORDER BY a.end_ts LIMIT 10;

\echo '== Q5  WINDOW: rank resources by booked hours in the last 90 days (RANK vs DENSE_RANK vs ROW_NUMBER)'
WITH hrs AS (
  SELECT r.resource_code, t.type_name,
         ROUND(SUM(EXTRACT(EPOCH FROM b.end_ts - b.start_ts)) / 3600, 1) AS booked_hours
  FROM resource r JOIN resource_type t USING (type_id)
  JOIN booking_item bi ON bi.resource_id = r.resource_id
  JOIN booking b ON b.booking_id = bi.booking_id
  WHERE b.status IN ('APPROVED','COMPLETED') AND b.start_ts >= CURRENT_DATE - 90 AND b.start_ts < CURRENT_DATE
  GROUP BY r.resource_code, t.type_name)
SELECT resource_code, type_name, booked_hours,
       RANK()       OVER (ORDER BY booked_hours DESC)                     AS overall_rank,
       DENSE_RANK() OVER (ORDER BY booked_hours DESC)                     AS dense_rank,
       ROW_NUMBER() OVER (PARTITION BY type_name ORDER BY booked_hours DESC) AS rank_within_type,
       NTILE(4)     OVER (ORDER BY booked_hours DESC)                     AS utilisation_quartile
FROM hrs ORDER BY overall_rank LIMIT 20;

\echo '== Q6  CTE: monthly utilisation per resource type (last 4 months) with month-over-month change (LAG)'
WITH monthly AS (
  SELECT date_trunc('month', b.start_ts)::date AS month, t.type_name,
         SUM(EXTRACT(EPOCH FROM b.end_ts - b.start_ts)) / 3600 AS hours
  FROM booking b JOIN booking_item bi USING (booking_id)
  JOIN resource r USING (resource_id) JOIN resource_type t USING (type_id)
  WHERE b.status IN ('APPROVED','COMPLETED') AND b.start_ts >= date_trunc('month', CURRENT_DATE) - INTERVAL '4 months'
  GROUP BY 1, 2)
SELECT month, type_name, ROUND(hours, 1) AS booked_hours,
       ROUND(hours - LAG(hours) OVER (PARTITION BY type_name ORDER BY month), 1) AS change_vs_prev_month
FROM monthly ORDER BY type_name, month;

\echo '== Q7  Departments whose booked hours are ABOVE the institutional average (CTE + subquery in HAVING)'
WITH dept_hours AS (
  SELECT d.dept_code, d.dept_name, SUM(EXTRACT(EPOCH FROM b.end_ts - b.start_ts)) / 3600 AS hours
  FROM department d JOIN app_user u ON u.dept_id = d.dept_id
  JOIN booking b ON b.user_id = u.user_id
  WHERE b.status IN ('APPROVED','COMPLETED')
  GROUP BY d.dept_code, d.dept_name)
SELECT dept_code, dept_name, ROUND(hours, 1) AS booked_hours,
       ROUND((SELECT AVG(hours) FROM dept_hours), 1) AS institutional_avg
FROM dept_hours
WHERE hours > (SELECT AVG(hours) FROM dept_hours)
ORDER BY hours DESC;

\echo '== Q8  CORRELATED subquery: each user''s longest booking (users with >= 3 bookings)'
SELECT u.univ_id, u.full_name, b.booking_ref, b.end_ts - b.start_ts AS duration
FROM app_user u JOIN booking b ON b.user_id = u.user_id
WHERE (b.end_ts - b.start_ts) = (SELECT MAX(b2.end_ts - b2.start_ts) FROM booking b2 WHERE b2.user_id = u.user_id)
  AND (SELECT count(*) FROM booking b3 WHERE b3.user_id = u.user_id) >= 3
ORDER BY duration DESC, u.univ_id LIMIT 15;

\echo '== Q9  SET OPERATION – INTERSECT: resources that were requested AND approved in the last 60 days'
SELECT r.resource_code FROM booking b JOIN booking_item bi USING (booking_id) JOIN resource r USING (resource_id)
 WHERE b.created_at >= CURRENT_DATE - 60
INTERSECT
SELECT r.resource_code FROM booking b JOIN booking_item bi USING (booking_id) JOIN resource r USING (resource_id)
 WHERE b.status IN ('APPROVED','COMPLETED') AND b.created_at >= CURRENT_DATE - 60
ORDER BY 1;

\echo '== Q10 SET OPERATION – EXCEPT: resources requested in the last 60 days but NEVER approved in that window'
SELECT r.resource_code FROM booking b JOIN booking_item bi USING (booking_id) JOIN resource r USING (resource_id)
 WHERE b.created_at >= CURRENT_DATE - 60
EXCEPT
SELECT r.resource_code FROM booking b JOIN booking_item bi USING (booking_id) JOIN resource r USING (resource_id)
 WHERE b.status IN ('APPROVED','COMPLETED') AND b.created_at >= CURRENT_DATE - 60;

\echo '== Q11 SET OPERATION – UNION: every user who interacted with the system this month (booked OR approved OR reported maintenance)'
SELECT u.univ_id, u.full_name, 'BOOKED' AS activity FROM app_user u JOIN booking b ON b.user_id = u.user_id
 WHERE b.created_at >= date_trunc('month', CURRENT_DATE)
UNION
SELECT u.univ_id, u.full_name, 'APPROVED' FROM app_user u JOIN approval a ON a.approver_id = u.user_id
 WHERE a.decided_at >= date_trunc('month', CURRENT_DATE)
UNION
SELECT u.univ_id, u.full_name, 'REPORTED_FAULT' FROM app_user u JOIN maintenance m ON m.reported_by = u.user_id
 WHERE m.start_ts >= date_trunc('month', CURRENT_DATE)
ORDER BY 3, 1;

\echo '== Q12 LEFT JOIN: resources that have NEVER been booked'
SELECT r.resource_code, r.resource_name, r.status
FROM resource r LEFT JOIN booking_item bi ON bi.resource_id = r.resource_id
WHERE bi.booking_id IS NULL;

\echo '== Q13 RIGHT JOIN: every location with the number of resources it hosts (including empty store rooms)'
SELECT l.room_code, l.location_type, count(r.resource_id) AS resources
FROM resource r RIGHT JOIN location l ON l.location_id = r.location_id
GROUP BY l.room_code, l.location_type ORDER BY resources, l.room_code;

\echo '== Q14 FULL OUTER JOIN: approved bookings vs actual usage – find no-shows and unbooked usage'
SELECT b.booking_ref, b.start_ts, u.check_in,
       CASE WHEN u.usage_id IS NULL THEN 'NO-SHOW' WHEN b.booking_id IS NULL THEN 'USAGE WITHOUT BOOKING' ELSE 'OK' END AS outcome
FROM (SELECT * FROM booking WHERE status IN ('APPROVED','COMPLETED') AND end_ts < now()) b
FULL OUTER JOIN usage_log u ON u.booking_id = b.booking_id
WHERE u.usage_id IS NULL OR b.booking_id IS NULL
ORDER BY b.start_ts DESC NULLS LAST LIMIT 15;

\echo '== Q15 CROSS JOIN + recursive CTE: hour-by-hour free/busy grid for computer labs tomorrow'
WITH RECURSIVE slots(h) AS (SELECT 8 UNION ALL SELECT h + 1 FROM slots WHERE h < 19)
SELECT r.resource_code,
       string_agg(CASE WHEN fn_conflict_count(r.resource_id, (CURRENT_DATE + 1) + make_time(s.h,0,0),
                                                (CURRENT_DATE + 1) + make_time(s.h+1,0,0)) > 0 THEN '#' ELSE '.' END,
                  '' ORDER BY s.h) AS "08..19 (# = busy)"
FROM resource r CROSS JOIN slots s
WHERE r.type_id = 1
GROUP BY r.resource_code ORDER BY r.resource_code;

\echo '== Q16 GROUP BY ROLLUP: booking counts by department and status with sub-totals'
SELECT COALESCE(d.dept_code, 'ALL') AS dept, COALESCE(b.status, 'ALL') AS status, count(*) AS bookings
FROM booking b JOIN app_user u ON u.user_id = b.user_id JOIN department d ON d.dept_id = u.dept_id
GROUP BY ROLLUP (d.dept_code, b.status)
ORDER BY d.dept_code NULLS LAST, b.status NULLS LAST;

\echo '== Q17 Running total of approved hours per day this month (window SUM ... ROWS UNBOUNDED PRECEDING)'
SELECT day, hours, SUM(hours) OVER (ORDER BY day ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_hours
FROM (SELECT b.start_ts::date AS day, ROUND(SUM(EXTRACT(EPOCH FROM b.end_ts - b.start_ts))/3600, 1) AS hours
      FROM booking b WHERE b.status IN ('APPROVED','COMPLETED') AND b.start_ts >= CURRENT_DATE - 30
      GROUP BY 1) x
ORDER BY day;

\echo '== Q18 Peak hours: which hour of the day has the most bookings starting (mode)'
SELECT EXTRACT(HOUR FROM start_ts)::int AS hour_of_day, count(*) AS bookings,
       RANK() OVER (ORDER BY count(*) DESC) AS rnk
FROM booking WHERE status IN ('APPROVED','COMPLETED') GROUP BY 1 ORDER BY bookings DESC LIMIT 5;

\echo '== Q19 Views in action'
SELECT current_state, count(*) FROM v_current_availability GROUP BY current_state;
SELECT * FROM v_current_availability WHERE current_state <> 'AVAILABLE' ORDER BY resource_code;
SELECT booking_ref, requested_by, resources, start_ts FROM v_pending_approvals ORDER BY start_ts LIMIT 10;
SELECT * FROM v_resource_utilization_30d ORDER BY utilization_pct DESC LIMIT 10;
SELECT * FROM fn_monthly_utilization_report((CURRENT_DATE - 30)) WHERE bookings > 0 ORDER BY utilization_pct DESC LIMIT 10;

\echo '== Q20 Index performance demo on a 200 000-row copy of BOOKING (EXPLAIN ANALYZE before/after)'
BEGIN;
CREATE TEMP TABLE perf_booking AS
SELECT g AS booking_id, (g % 40) + 1 AS resource_id,
       (CURRENT_DATE - 200) + (g % 9000) * INTERVAL '1 hour' AS start_ts,
       (CURRENT_DATE - 200) + (g % 9000) * INTERVAL '1 hour' + INTERVAL '2 hour' AS end_ts
FROM generate_series(1, 200000) g;
ANALYZE perf_booking;
EXPLAIN ANALYZE SELECT count(*) FROM perf_booking
 WHERE resource_id = 4 AND start_ts < CURRENT_DATE + TIME '12:00' AND CURRENT_DATE + TIME '10:00' < end_ts;
CREATE INDEX idx_perf_res_time ON perf_booking (resource_id, start_ts, end_ts);
ANALYZE perf_booking;
EXPLAIN ANALYZE SELECT count(*) FROM perf_booking
 WHERE resource_id = 4 AND start_ts < CURRENT_DATE + TIME '12:00' AND CURRENT_DATE + TIME '10:00' < end_ts;
ROLLBACK;   -- TCL: discard the demo table

\echo '== Q21 JSONB query using the GIN index: equipment with 4 GPUs or HDMI ports'
SELECT resource_code, resource_name, specs FROM resource WHERE specs @> '{"gpus": 4}' OR specs ? 'hdmi';
