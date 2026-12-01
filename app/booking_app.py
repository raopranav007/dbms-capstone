#!/usr/bin/env python3
"""
PROJECT 1 – Smart Campus Resource & Lab Booking System
Application-integration + SQL-injection-prevention demo (CO3 / CO4).

    pip install psycopg2-binary
    export PGHOST=localhost PGUSER=postgres PGPASSWORD=... PGDATABASE=p1_campus_booking
    python app/booking_app.py              # runs the scripted demo
    python app/booking_app.py --interactive

What it shows
  1. A VULNERABLE search that builds SQL with string formatting  -> injection works.
  2. The SAFE version using bind parameters (%s)                    -> injection fails.
  3. Booking through the stored procedure inside a transaction with
     commit / rollback handled by the application.
  4. Row-level identity: the app sets app.current_user_id after "login".
"""
import os, sys, datetime as dt
import psycopg2
from psycopg2 import errors

DSN = os.environ.get("DATABASE_URL", "")          # empty -> libpq env vars (PGHOST, PGUSER, ...)
PAYLOAD = "' OR 1=1 --"


def connect():
    con = psycopg2.connect(DSN or None, dbname=os.environ.get("PGDATABASE", "p1_campus_booking"))
    con.autocommit = False
    return con


# ------------------------------------------------------------------ 1. vulnerable
def search_resources_UNSAFE(cur, keyword):
    sql = "SELECT resource_code, resource_name, status FROM resource " \
          "WHERE status = 'ACTIVE' AND resource_name ILIKE '%" + keyword + "%'"      # <-- NEVER DO THIS
    cur.execute(sql)
    return cur.fetchall()


# ------------------------------------------------------------------ 2. safe
def search_resources_safe(cur, keyword):
    cur.execute("SELECT resource_code, resource_name, status FROM resource "
                "WHERE status = 'ACTIVE' AND resource_name ILIKE %s",
                ("%" + keyword + "%",))                                               # value travels separately
    return cur.fetchall()


def login(cur, univ_id):
    cur.execute("SELECT user_id, full_name, user_role FROM app_user WHERE univ_id = %s AND is_active", (univ_id,))
    return cur.fetchone()


# ------------------------------------------------------------------ 3. transactional booking
def book(con, user_id, codes, start, end, purpose, attendees=1):
    with con.cursor() as cur:
        try:
            cur.execute("SET LOCAL app.current_user_id = %s", (str(user_id),))
            cur.execute("CALL sp_create_booking(%s, %s, %s, %s, %s, %s, NULL, NULL)",
                        (user_id, list(codes), start, end, purpose, attendees))
            booking_id, status = cur.fetchone()
            con.commit()
            return f"OK  booking_id={booking_id} status={status}"
        except psycopg2.Error as e:
            con.rollback()                                                            # nothing half-saved
            return f"ROLLED BACK  {e.diag.message_primary}"


def demo():
    con = connect()
    cur = con.cursor()
    print("== 1. Normal search 'projector' (safe):", len(search_resources_safe(cur, "projector")), "rows")
    print("== 2. Injection payload", repr(PAYLOAD))
    rows = search_resources_UNSAFE(cur, PAYLOAD)
    print("   UNSAFE query returned", len(rows), "rows – including", [r[0] for r in rows if r[2] != 'ACTIVE'], "(not ACTIVE!)")
    print("   SAFE   query returned", len(search_resources_safe(cur, PAYLOAD)), "rows")
    con.rollback()

    print("== 3. Login with injection payload as user id:", login(cur, "' OR '1'='1"))
    user = login(cur, "F0056")
    print("   Login F0056 ->", user)
    con.rollback()

    day = dt.date.today() + dt.timedelta(days=70)
    s1, e1 = dt.datetime.combine(day, dt.time(10)), dt.datetime.combine(day, dt.time(12))
    s2, e2 = dt.datetime.combine(day, dt.time(11)), dt.datetime.combine(day, dt.time(13))
    print("== 4. Book LAB-201 10-12:", book(con, user[0], ["LAB-201"], s1, e1, "APP-DEMO lab"))
    print("   Book LAB-201 11-13:", book(con, user[0], ["LAB-201"], s2, e2, "APP-DEMO clash"))
    # tidy up so the demo can be re-run
    cur.execute("DELETE FROM booking_audit WHERE booking_id IN (SELECT booking_id FROM booking WHERE purpose LIKE 'APP-DEMO%')")
    cur.execute("DELETE FROM booking WHERE purpose LIKE 'APP-DEMO%'")
    con.commit()
    con.close()


def interactive():
    con = connect(); cur = con.cursor()
    while True:
        kw = input("search keyword (blank to quit): ").strip()
        if not kw:
            break
        for r in search_resources_safe(cur, kw):
            print("  ", r)
        con.rollback()


if __name__ == "__main__":
    interactive() if "--interactive" in sys.argv else demo()
