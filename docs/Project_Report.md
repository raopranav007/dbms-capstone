# 1. Introduction

Universities share computer labs, seminar halls, smart classrooms, projectors, IoT kits, 3D printers and research equipment between many departments. When bookings are handled over e-mail or spreadsheets the same lab is promised to two classes, nobody knows which projector is under repair, and management cannot see which rooms are under-used.

The **Smart Campus Resource & Lab Booking System** is a PostgreSQL database that centralises resource discovery, booking, approval, cancellation, maintenance, actual usage (check-in/out) and utilisation analytics. Clashes are impossible at database level: a trigger, row locks and a stored-procedure API guarantee that no resource is ever double-allocated, even when two people press "Book" at the same moment.

# 2. Objectives and Scope

| # | Objective | How it is met |
|---|---|---|
| O1 | Centralise resources and availability | RESOURCE, LOCATION, BUILDING tables, `v_current_availability` view |
| O2 | Prevent overlapping bookings | `trg_booking_item_conflict` + row lock on RESOURCE, half-open intervals |
| O3 | Approval, cancellation, rescheduling | `sp_decide_booking`, `sp_cancel_booking`, `sp_reschedule_booking` |
| O4 | Track maintenance and downtime | MAINTENANCE table + `trg_maintenance_sync` |
| O5 | Record actual usage | USAGE_LOG + `sp_record_usage` |
| O6 | Analyse utilisation and capacity | window/CTE queries, `fn_monthly_utilization_report`, star schema `dw.*` |

**In scope:** rooms and movable equipment, single- and multi-resource bookings, approval workflow, maintenance windows, usage logging, analytics, RBAC.
**Out of scope:** timetable generation, payments/charging, physical access control hardware.

# 3. Stakeholders and Users

| Stakeholder | Database role | Main capabilities |
|---|---|---|
| Student | `p1_student` | View availability, book student-bookable items (projectors, IoT kits, 3D printers), see only own bookings (RLS) |
| Faculty | `p1_faculty` | Everything a student can do + book labs/halls, reschedule, booking report |
| Lab/Resource coordinator | `p1_coordinator` | Approve/reject, manage resources and maintenance, read all data |
| Department administrator | `p1_admin` | Full DML on operational tables, cannot alter audit trail |
| Maintenance staff | `p1_maintenance` | Read resources, update only status/end/cost of maintenance jobs (column privilege) |
| Management | `p1_management` | Read-only views, utilisation functions, data warehouse |

# 4. Requirements

## 4.1 Functional requirements

- **FR1** Register departments, buildings, locations, resource types and resources (with JSON specifications).
- **FR2** Search resources free in a given interval, filtered by type and capacity.
- **FR3** Create a booking for one or more resources in one atomic operation.
- **FR4** Reject a booking that overlaps an existing active booking or a maintenance window.
- **FR5** Route bookings for approval-required types to coordinators; auto-approve the others.
- **FR6** Cancel and reschedule bookings, keeping a cancellation history.
- **FR7** Record maintenance windows; mark resources under maintenance and cancel clashing bookings.
- **FR8** Record check-in/check-out and number of actual users.
- **FR9** Produce utilisation, peak-hour, no-show and department reports.
- **FR10** Audit every booking status change.

## 4.2 Non-functional requirements

- **NFR1 Consistency** – no double allocation under concurrent access (verified by TC-28 and the two-session demo).
- **NFR2 Security** – least privilege, row-level security, no dynamic SQL built from user input.
- **NFR3 Performance** – clash check must use an index (`idx_booking_item_resource`, `idx_booking_active_time`).
- **NFR4 Auditability** – append-only `booking_audit` table.
- **NFR5 Portability** – plain PostgreSQL 14+; one script (`run_all.sh`) rebuilds everything.

# 5. Business Rules

| ID | Rule | Enforced by |
|---|---|---|
| BR1 | A resource cannot have two PENDING/APPROVED/COMPLETED bookings whose intervals overlap. Intervals are half-open `[start, end)`, so 10–12 and 12–14 do not overlap. | Trigger `trg_booking_item_conflict` |
| BR2 | A resource cannot be booked during a maintenance window. | Same trigger, `fn_conflict_count` |
| BR3 | A booking may not exceed `max_booking_hours` of its resource type and must end after it starts (≤ 12 h). | Trigger + CHECK constraints |
| BR4 | Students may book only types marked `student_bookable`. | `sp_create_booking` |
| BR5 | Every status change is written to `booking_audit`. | Trigger `trg_booking_status_audit` |
| BR6 | Opening maintenance marks the resource UNDER_MAINTENANCE and auto-cancels clashing future bookings; closing the last open job re-activates it. | Trigger `trg_maintenance_sync` |
| BR7 | Only COORDINATOR/ADMIN users may approve or reject, and only PENDING bookings. | `sp_decide_booking` |
| BR8 | Only the owner or a coordinator/admin may cancel, and only before the booking starts. | `sp_cancel_booking` |
| BR9 | A user may only create bookings for himself/herself (session identity). | `sp_create_booking` checks `app.current_user_id` |
| BR10 | Retired resources can never be booked. | Trigger |

# 6. Conceptual Design (ER / EER)

## 6.1 Entities

DEPARTMENT, APP_USER, BUILDING, LOCATION, RESOURCE_TYPE, RESOURCE, BOOKING, BOOKING_ITEM (associative), APPROVAL, CANCELLATION, MAINTENANCE, USAGE_LOG, BOOKING_AUDIT (13 tables).

## 6.2 Relationships, cardinality and participation

| Relationship | Cardinality | Participation |
|---|---|---|
| DEPARTMENT *employs/enrols* APP_USER | 1 : N | User total (every user belongs to a department); department partial |
| BUILDING *contains* LOCATION | 1 : N | Location total |
| LOCATION *hosts* RESOURCE | 1 : N | Resource total; location partial (store rooms may be empty) |
| RESOURCE_TYPE *classifies* RESOURCE | 1 : N | Resource total |
| APP_USER *makes* BOOKING | 1 : N | Booking total |
| BOOKING *reserves* RESOURCE | **M : N** via BOOKING_ITEM | Booking total (≥ 1 item); resource partial |
| BOOKING *is decided by* APPROVAL | 1 : 0..1 | Approval total; booking partial |
| BOOKING *is cancelled by* CANCELLATION | 1 : 0..1 | Cancellation total |
| RESOURCE *undergoes* MAINTENANCE | 1 : N | Maintenance total |
| BOOKING_ITEM *is used in* USAGE_LOG | 1 : 0..1 | Usage total (composite FK) |

## 6.3 EER features

- **Specialisation of APP_USER** into Student, Faculty, Coordinator, Admin, Maintenance, Management – *disjoint* and *total*. Mapped with the single-table strategy (discriminator `user_role`) because the sub-types have no extra attributes.
- **Specialisation of RESOURCE** into *Space* (lab, hall, classroom) and *Equipment* (projector, kit, printer) – disjoint, total. Mapped through RESOURCE_TYPE, which also carries the booking policy; type-specific attributes live in the `specs` JSONB column (and in MongoDB, section 15).
- **Aggregation:** the relationship BOOKING–RESOURCE (BOOKING_ITEM) participates in another relationship, USAGE_LOG, which is why USAGE_LOG references the composite key `(booking_id, resource_id)`.

## 6.4 ER diagram

The diagram below is generated from the live database catalogue (crow's-foot notation; a bar means mandatory, a circle optional, a crow's foot "many").

![ER diagram – Smart Campus Resource & Lab Booking](er_diagram.png){width=6.5in}

# 7. Relational Schema and Data Dictionary

All primary keys are surrogate `SERIAL` keys; natural candidate keys are declared `UNIQUE` (`dept_code`, `univ_id`, `email`, `room_code`, `resource_code`, `booking_ref`). The full DDL is in `sql/01_schema.sql`.

{{DATA_DICTIONARY}}

# 8. Functional Dependencies and Normalisation

## 8.1 Starting point – the paper booking form (UNF)

`BOOKING_FORM(booking_ref, univ_id, user_name, email, user_role, dept_code, dept_name, purpose, start_ts, end_ts, status, {resource_code, resource_name, type_name, requires_approval, max_hours, room_code, building_code, building_name, capacity}, approver_univ_id, approver_name, decision, decided_at)`

The braces mark a **repeating group**: one form lists several resources.

## 8.2 Functional dependencies

- FD1 `booking_ref → univ_id, purpose, start_ts, end_ts, status, attendees`
- FD2 `univ_id → user_name, email, user_role, dept_code` and `email → univ_id` (email is a candidate key)
- FD3 `dept_code → dept_name`
- FD4 `resource_code → resource_name, type_name, room_code, capacity, status`
- FD5 `type_name → requires_approval, max_hours, student_bookable`
- FD6 `room_code → building_code, floor_no, location_type, seating_capacity`
- FD7 `building_code → building_name, floors`
- FD8 `booking_ref → approver_univ_id, decision, decided_at` (at most one approval)
- FD9 `{booking_ref, resource_code} → quantity, check_in, check_out, actual_users`

## 8.3 Decomposition

| Step | Problem found | Action |
|---|---|---|
| **1NF** | Repeating group of resources | Move each resource line to its own row; key becomes `{booking_ref, resource_code}` |
| **2NF** | Partial dependencies on the composite key: FD1 depends only on `booking_ref`, FD4 only on `resource_code` | Split into BOOKING(booking_ref …), RESOURCE(resource_code …) and BOOKING_ITEM(booking_ref, resource_code, quantity) |
| **3NF** | Transitive dependencies: `booking_ref → univ_id → user_name`; `univ_id → dept_code → dept_name`; `resource_code → type_name → max_hours`; `resource_code → room_code → building_code → building_name` | Create APP_USER, DEPARTMENT, RESOURCE_TYPE, LOCATION, BUILDING |
| **3NF** | Approval and cancellation attributes are NULL for most bookings (insertion/deletion anomalies) | Separate APPROVAL and CANCELLATION (1 : 0..1) |
| **BCNF** | In every final table each determinant is a candidate key. APP_USER has two candidate keys (`univ_id`, `email`) – both are keys, so BCNF holds. | — |

**Anomalies removed:** changing a building name now updates one row (update anomaly); a new resource can be registered before it is ever booked (insertion anomaly); deleting the last booking of a projector no longer deletes the projector (deletion anomaly).

**Deliberate exception:** `booking_audit` stores `old_status/new_status` copies – audit tables are history and must not change when the source row changes.

# 9. SQL Implementation

| File | Contents | Syllabus |
|---|---|---|
| `01_schema.sql` | DDL, PK/FK/UNIQUE/CHECK, referential actions, comments | DDL, integrity |
| `02_functions_procedures_triggers.sql` | 4 functions (one with explicit cursor), 5 procedures, 4 triggers | CO3 |
| `03_seed_data.sql` | Realistic data relative to `CURRENT_DATE` (past, today, future) | DML |
| `04_views_indexes.sql` | 5 views, 6 indexes, EXPLAIN before/after | CO2 |
| `05_queries.sql` | 21 query groups (below) | CO2 |
| `06_transactions.sql` | 8 transaction scenarios incl. the mandatory Lab-305 challenge | TCL, ACID |
| `07_concurrency_session_A/B.sql` | Two-session double-booking, deadlock, ordered locking | Concurrency |
| `08_security_rbac.sql` | Roles, grants, column privilege, RLS, injection demo, PREPARE | DCL, security |
| `09_star_schema_etl.sql` | Star schema + ETL procedure + OLAP queries | CO4 |
| `10_test_cases.sql` | 29 automated tests | Testing |

## 9.1 Query catalogue

| Query | Requirement from brief | Concepts |
|---|---|---|
| Q1, Q2 | Resources available in a requested interval | INNER JOIN, NOT EXISTS, function call |
| Q3 | Detect overlapping bookings | SELF JOIN, interval predicate |
| Q4 | Back-to-back bookings | SELF JOIN |
| Q5 | Rank resources by utilisation | RANK, DENSE_RANK, ROW_NUMBER, NTILE, CTE |
| Q6 | Monthly utilisation | CTE, LAG |
| Q7 | Departments above institutional average | CTE + scalar subqueries |
| Q8 | Longest booking per user | Correlated subquery |
| Q9–Q11 | Requested vs approved resources | INTERSECT, EXCEPT, UNION |
| Q12–Q14 | Never-booked, rooms with no resources, no-shows | LEFT, RIGHT, FULL OUTER JOIN |
| Q15 | Hour-by-hour free/busy grid | Recursive CTE, CROSS JOIN |
| Q16 | Department × status sub-totals | GROUP BY ROLLUP |
| Q17, Q18 | Running totals, peak hours | Window SUM, RANK |
| Q19 | Views in action | Views, cursor function |
| Q20 | Index justification | EXPLAIN ANALYZE on 200 000 rows |
| Q21 | JSON specification search | JSONB operators, GIN index |

# 10. Views and Indexes

| View | Purpose |
|---|---|
| `v_current_availability` | Live state of every resource: AVAILABLE / IN_USE / UNDER_MAINTENANCE / RETIRED, plus next booking |
| `v_booking_details` | Flattened booking report for faculty and management |
| `v_pending_approvals` | Coordinator work queue |
| `v_resource_utilization_30d` | Rolling 30-day utilisation % |
| `v_public_schedule` | Student-safe timetable without personal data |

| Index | Justification |
|---|---|
| `idx_booking_item_resource (resource_id, booking_id)` | The PK starts with booking_id, so "all bookings of resource X" – the clash check – needed its own index |
| `idx_booking_active_time (start_ts, end_ts) WHERE status IN (…)` | Partial index: only live bookings take part in clash checks |
| `idx_booking_user_start` | "My bookings" page, per-user reports |
| `idx_maintenance_resource_time` | Maintenance part of the clash check |
| `idx_resource_specs_gin` | JSONB containment queries (`specs @> '{"gpus":4}'`) |
| `idx_approval_approver` | Approver workload report |

**Measured effect (Q20, 200 000 rows):** {{PERF}}. On the small seed tables the planner may still choose a sequential scan, which is correct behaviour when a table fits in a few pages.

# 11. Stored Procedures, Functions, Cursors and Triggers

{{OBJECT_SUMMARY}}

| Object | Type | What it does |
|---|---|---|
| `fn_conflict_count` | Function | Counts bookings + maintenance windows overlapping an interval |
| `fn_is_resource_available` | Function | Boolean availability test used by queries and the app |
| `fn_resource_utilization_pct` | Function | Booked hours ÷ operating hours (12 h/day) |
| `fn_monthly_utilization_report` | Function with **explicit cursor** | Iterates resources with `OPEN/FETCH/CLOSE` and returns a report row per resource |
| `sp_create_booking` | Procedure | Validates user/policy, locks resources in id order, inserts header + items, auto-approves |
| `sp_decide_booking` | Procedure | Approve/reject with `SELECT … FOR UPDATE` so two approvers cannot both decide |
| `sp_cancel_booking` / `sp_reschedule_booking` | Procedures | Cancellation history; reschedule re-checks clashes and resets to PENDING |
| `sp_record_usage` | Procedure | Check-in / check-out; completes the booking after the last check-out |
| `trg_booking_item_conflict` | BEFORE trigger | Lock + clash + duration check (BR1–BR3, BR10) |
| `trg_booking_reschedule_check` | BEFORE trigger | Same check when times change |
| `trg_booking_status_audit` | AFTER trigger | Audit trail (BR5) |
| `trg_maintenance_sync` | AFTER trigger | BR6 |

# 12. Transaction Management

| Scenario | What is demonstrated | Result |
|---|---|---|
| T1 | Mandatory challenge: Lab-305 booked 10:00–12:00, approved, **COMMIT** | Saved |
| T2 | Request 11:00–13:00 overlaps → exception → **ROLLBACK** | Nothing saved |
| T3 | Request 12:00–14:00 (touching, not overlapping) → **COMMIT** | Saved |
| T4 | **Atomicity**: SH-01 + PRJ-001 in one booking, PRJ-001 busy | SH-01 is *not* booked either |
| T5 | **SAVEPOINT**: first IoT booking kept, failed second step undone with `ROLLBACK TO SAVEPOINT`, alternative kit booked | Two bookings saved |
| T6 | Cancellation through procedure + audit rows by trigger | Audit trail shows PENDING → APPROVED → CANCELLED |
| T7 | Trigger chain: maintenance opened → booking auto-cancelled → maintenance closed → resource ACTIVE | Consistent state |
| T8 | **Durability**: new transaction sees all committed work | — |

**ACID mapping.** *Atomicity* – a procedure call runs inside the caller's transaction, so one failing item undoes the header and all other items (T4). *Consistency* – CHECK/FK constraints and triggers reject every state that breaks a business rule. *Isolation* – row locks on RESOURCE serialise competing bookings (section 13). *Durability* – PostgreSQL's write-ahead log makes committed bookings survive a crash.

# 13. Concurrency Control

**The problem.** Under READ COMMITTED, two transactions that both run "is LAB-306 free from 10 to 12? → yes → insert" can both see *no clash* because neither sees the other's uncommitted row. Both commit and the lab is double-booked – a *write-skew / lost-update* anomaly.

**The solution.** Before checking, every booking path executes `SELECT … FROM resource WHERE resource_id = … FOR UPDATE`. The second transaction blocks on that row until the first commits; its next statement takes a fresh snapshot, sees the committed booking, and raises `BOOKING_CONFLICT`.

| Time | Session A | Session B |
|---|---|---|
| t0 | `BEGIN; CALL sp_create_booking(LAB-306, 10–12)` → locks LAB-306, inserts | |
| t1 | (holds lock, sleeps 5 s) | `BEGIN; CALL sp_create_booking(LAB-306, 11–13)` → **waits** |
| t5 | `COMMIT` | lock granted, re-check sees A's row → `ERROR BOOKING_CONFLICT` → `ROLLBACK` |

**Deadlocks.** Part 2 of the demo locks LAB-306→PRJ-002 in A and PRJ-002→LAB-306 in B. PostgreSQL detects the cycle after `deadlock_timeout` (1 s) and aborts one transaction. Part 3 repeats the same pair through `sp_create_booking`, which always locks in ascending `resource_id` order, so the waits form a queue instead of a cycle – no deadlock.

**Isolation level choice.** READ COMMITTED + explicit row locks was chosen because it gives the highest throughput for unrelated bookings (different resources never block each other). SERIALIZABLE would also prevent the anomaly but forces the application to retry serialization failures. A PostgreSQL `EXCLUDE USING gist` constraint on a range column is a declarative alternative, used in Project 3.

Evidence: `output/07_concurrency_session_A.txt`, `output/07_concurrency_session_B.txt` and test TC-28 (a real second connection via `dblink` waits and times out while the first holds the lock).

# 14. Security

## 14.1 Role-based access control

| Privilege | student | faculty | coordinator | maintenance | management | admin |
|---|---|---|---|---|---|---|
| Read catalogue & public schedule | ✔ | ✔ | ✔ | partial | views | ✔ |
| Read own bookings | ✔ (RLS) | ✔ | all | – | via views | all |
| Book / cancel via procedures | ✔ | ✔ | ✔ | – | – | ✔ |
| Approve / reject | – | – | ✔ | – | – | ✔ |
| Update maintenance | – | – | ✔ | status/end/cost only | – | ✔ |
| Direct INSERT/UPDATE on BOOKING | – | – | – | – | – | ✔ |
| Delete audit rows | – | – | – | – | – | – |

Group roles (`NOLOGIN`) represent job functions; login accounts inherit them. Procedures are `SECURITY DEFINER` with a fixed `search_path`, so users can book *only* through the validated API, never by writing to tables directly. Row-level security (`pol_booking_owner`) lets a student see only rows where `user_id = current_setting('app.current_user_id')`.

## 14.2 SQL-injection prevention

`08_security_rbac.sql` contains an intentionally vulnerable function that concatenates the keyword into the SQL text. The payload `' OR 1=1 --` turns the filter into a tautology and returns retired and under-maintenance resources. The safe function passes the keyword with `EXECUTE … USING $1`, and the same payload returns 0 rows. The Python application (`app/booking_app.py`) repeats the experiment through a driver: the f-string query leaks every row, the `%s`-parameterised query does not, and a login attempt with the payload fails. Server-side `PREPARE/EXECUTE` is also shown.

# 15. CO4 Extension – Analytics, NoSQL and Cloud

## 15.1 Star schema and ETL

`dw.fact_resource_booking` (grain: one booking × one resource) with measures *booked_hours, used_hours, attendees, actual_users, is_no_show, is_cancelled* and dimensions `dim_date`, `dim_time_slot`, `dim_resource`, `dim_department`. `dw.sp_etl_refresh()` extracts from the operational tables, transforms (hours, no-show flag, academic term), loads dimensions with SCD-1 upserts and reloads the fact table atomically, logging each run in `dw.etl_run_log`. OLAP queries use star joins, `CUBE` and weekday/weekend splits for capacity planning.

## 15.2 MongoDB document store

`nosql/mongo_maintenance_reports.js` stores maintenance reports and equipment metadata whose shape differs per equipment type (lists of faulty PCs, printer temperatures, lamp hours, photos). It shows JSON-schema validation, CRUD, multikey and unique indexes and four aggregation pipelines (`$group`, `$unwind`, `$project`, `$lookup`).

| Criterion | PostgreSQL (bookings) | MongoDB (reports) |
|---|---|---|
| Data shape | Fixed, highly related | Varies per equipment type, nested arrays |
| Integrity needs | FKs, overlap rule, multi-row ACID | Single-document writes |
| Typical access | Joins, aggregates, locking | Read whole report, tag/fault analytics |
| Decision | Keep relational | Store as documents, linked by `maintenance_id` / `resource_code` |

## 15.3 Cloud deployment (optional)

The scripts run unchanged on any managed PostgreSQL (AWS RDS, Azure Database for PostgreSQL, Google Cloud SQL, Neon, Supabase): create the database, set `PGHOST/PGUSER/PGPASSWORD`, run `run_all.sh`. Managed services usually do not grant superuser – create roles with the provided admin account (it has CREATEROLE). The MongoDB script runs on a free MongoDB Atlas M0 cluster with `mongosh "mongodb+srv://…"`.

# 16. Testing

{{TEST_RESULTS}}

# 17. Dataset

The seed script generates a realistic, conflict-free history: bookings spread over the last 120 days and the next 30 days, so the views always show past, current and future activity. All timestamps are expressed relative to `CURRENT_DATE`.

{{ROW_COUNTS}}

# 18. How to Run

1. Install PostgreSQL 14 or later and make sure `psql` is on the PATH.
2. Set the connection variables, e.g. `export PGHOST=localhost PGUSER=postgres PGPASSWORD=yourpassword`.
3. Run `./run_all.sh` (Linux/macOS/Git-Bash). The database `p1_campus_booking` is (re)created and each script's output is saved in `output/`.
4. Windows without Bash: run the files in `sql/` in numeric order with `psql -d p1_campus_booking -f <file>`; for file 07 open two terminals and run A, then B within one second.
5. Optional: `pip install psycopg2-binary` and `python app/booking_app.py`; `mongosh nosql/mongo_maintenance_reports.js`.

# 19. Syllabus Coverage Checklist

| Requirement (brief) | Where |
|---|---|
| 10+ normalised tables, 200+ records | 13 tables; see section 17 |
| ER/EER with cardinality/participation | Section 6 |
| FDs and normalisation to 3NF/BCNF | Section 8 |
| DDL, DML, DCL, TCL | Files 01, 03, 08, 06 |
| Joins (inner/outer/self/cross), subqueries, set operations | Q1–Q16 |
| Views, indexes, window functions, CTEs | File 04, Q5–Q7, Q15, Q17 |
| ≥2 triggers, ≥2 procedures, ≥1 function, ≥2 indexes, ≥3 transaction scenarios | 4 / 5 / 4 / 6 / 8 |
| Cursor | `fn_monthly_utilization_report` |
| Concurrency scenario | File 07, TC-28 |
| RBAC + SQL-injection prevention | File 08, `app/booking_app.py` |
| NoSQL / ETL / cloud | Files 09, `nosql/`, section 15.3 |
| Positive, negative, integrity, transaction and concurrency tests | File 10 |

# 20. Conclusion and Future Scope

The project turns a common scheduling pain point into a database that *cannot* be put into an inconsistent state: overlaps, retired equipment, unauthorised approvals and half-saved multi-resource bookings are all rejected by the DBMS itself, not just by application code. Future work: recurring (weekly) bookings via `generate_series`, waiting lists that auto-promote when a booking is cancelled, QR-code check-in from a mobile app, and a Power BI/Metabase dashboard on the `dw` schema.
