# Project 1 – Smart Campus Resource & Lab Booking System

DBMS capstone (ETCCMS304), implemented in **PostgreSQL 14+**, with a MongoDB extension and a Python integration demo.

## Folder structure

```
sql/
  01_schema.sql                        DDL: 13 tables, PK/FK/UNIQUE/CHECK
  02_functions_procedures_triggers.sql 4 functions (1 cursor), 5 procedures, 4 triggers
  03_seed_data.sql                     realistic data (dates relative to today)
  04_views_indexes.sql                 5 views, 6 indexes, EXPLAIN before/after
  05_queries.sql                       21 complex query groups (joins, subqueries, sets, windows, CTEs)
  06_transactions.sql                  COMMIT / ROLLBACK / SAVEPOINT scenarios + Lab-305 challenge
  07_concurrency_session_A.sql         two-session double-booking + deadlock demo (run with B)
  07_concurrency_session_B.sql
  08_security_rbac.sql                 roles, grants, row-level security, SQL-injection demo
  09_star_schema_etl.sql               star schema + ETL procedure + OLAP queries (CO4)
  10_test_cases.sql                    29 automated tests (prints PASS/FAIL)
nosql/mongo_maintenance_reports.js     MongoDB CRUD + aggregation (CO4)
app/booking_app.py                     Python app: safe vs unsafe SQL, transactional booking
docs/Project_Report.docx               full report (requirements, ER, FDs, normalisation, results)
docs/Project_Report.md                 report source (placeholders are filled by the build)
docs/er_diagram.png / .dot             ER diagram (crow's-foot)
output/                                sample output of every script from a real run
run_all.sh                             builds and demonstrates everything
```

## Quick start

```bash
export PGHOST=localhost PGUSER=postgres PGPASSWORD=yourpassword
./run_all.sh                 # creates database p1_campus_booking
```

On Windows without Bash, run the `sql/` files in numeric order:

```
psql -U postgres -c "CREATE DATABASE p1_campus_booking"
psql -U postgres -d p1_campus_booking -f sql/01_schema.sql
...   (02 → 06, 08, 09, 10)
```

For file 07 open **two** terminals, start `07_concurrency_session_A.sql` in the first and, within one second, `07_concurrency_session_B.sql` in the second.

`ERROR` lines in the output of files 06, 07 and 08 are **expected**. They are the negative demonstrations: a rejected overlapping booking, the deadlock victim, and permission-denied tests.

## Mandatory challenge (brief §8)

See `06_transactions.sql` T1–T3. Lab-305 is booked 10:00–12:00. A request for 11:00–13:00 is rejected and rolled back. A request for 12:00–14:00 is accepted because intervals are half-open `[start, end)`. Two-session behaviour: `07_concurrency_session_A/B.sql` and report section 13.

## Optional parts

```bash
pip install psycopg2-binary && PGDATABASE=p1_campus_booking python app/booking_app.py
mongosh nosql/mongo_maintenance_reports.js
```
