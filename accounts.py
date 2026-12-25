#!/usr/bin/env python3
"""Load the account master file for the custody warehouse.

Trades, positions, cash and pledges all carry an account_id, but
nothing in the warehouse says whose account it is, what kind of
account it is, or whether it is still open. Without a master file
a trade booked to a closed account, or to an account_id with a
typo in it, looks exactly like a good trade until someone chases
the NAV. This loader stages the account file with PUT/COPY into
ACCOUNTS_STAGING, then MERGEs it into ACCOUNTS on account_id, so
re-running a file updates rows instead of duplicating them. The
UNMAPPED_ACCOUNTS view in accounts_setup.sql then lists every
account_id used in trades, positions, cash balances, bank
balances or pledged holdings that has no master row, and
ACCOUNT_ACTIVITY shows the latest trade, position and cash date
per account so a closed or restricted account that is still
trading is caught the day it happens.

Usage:
    python3 accounts.py sample_accounts.csv
    python3 accounts.py accounts.csv --dry-run
    python3 accounts.py accounts.csv --validate-only

Run accounts_setup.sql once first to create the tables and views.
Credentials come only from environment variables, the same ones
etl.py uses:
    SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD,
    SNOWFLAKE_WAREHOUSE, SNOWFLAKE_DATABASE, SNOWFLAKE_SCHEMA
See .env.example.
"""

import argparse
import csv
import os
import sys
from datetime import date

ACCOUNT_FIELDS = [
    "account_id", "account_name", "account_type",
    "base_currency", "status", "opened_date",
]

ACCOUNT_TYPES = {"CUSTODY", "MARGIN", "RETIREMENT", "TRUST", "OMNIBUS"}
ACCOUNT_STATUSES = {"OPEN", "RESTRICTED", "CLOSED"}


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load the account master file into the "
                    "Snowflake custodian warehouse."
    )
    parser.add_argument("csv_file")
    parser.add_argument("--dry-run", action="store_true",
                        help="Validate and print what would load, without touching Snowflake")
    parser.add_argument("--validate-only", action="store_true",
                        help="Validate the file and exit")
    return parser.parse_args()


def read_rows(path):
    if not os.path.exists(path):
        raise FileNotFoundError(f"File not found: {path}")
    with open(path, newline="") as f:
        reader = csv.DictReader(f)
        if reader.fieldnames != ACCOUNT_FIELDS:
            raise ValueError(
                f"Expected columns {ACCOUNT_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in ACCOUNT_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        if row["account_id"] in seen:
            raise ValueError(f"Row {i}: duplicate account_id {row['account_id']}")
        seen.add(row["account_id"])
        if row["account_type"] not in ACCOUNT_TYPES:
            raise ValueError(
                f"Row {i}: account_type must be one of "
                f"{sorted(ACCOUNT_TYPES)}, got {row['account_type']}"
            )
        if row["status"] not in ACCOUNT_STATUSES:
            raise ValueError(
                f"Row {i}: status must be one of "
                f"{sorted(ACCOUNT_STATUSES)}, got {row['status']}"
            )
        currency = row["base_currency"]
        if len(currency) != 3 or not currency.isalpha() or not currency.isupper():
            raise ValueError(
                f"Row {i}: base_currency must be a 3-letter uppercase "
                f"code, got {currency}"
            )
        try:
            date.fromisoformat(row["opened_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: opened_date is not a valid YYYY-MM-DD date: "
                f"{row['opened_date']}"
            )
    return rows


def connect():
    try:
        import snowflake.connector
    except ImportError:
        print("Error: snowflake-connector-python is not installed. "
              "Run: pip install -r requirements.txt", file=sys.stderr)
        sys.exit(1)
    required = ["SNOWFLAKE_ACCOUNT", "SNOWFLAKE_USER", "SNOWFLAKE_PASSWORD",
                "SNOWFLAKE_WAREHOUSE", "SNOWFLAKE_DATABASE", "SNOWFLAKE_SCHEMA"]
    missing = [name for name in required if not os.environ.get(name)]
    if missing:
        print(f"Error: missing environment variables: {', '.join(missing)}",
              file=sys.stderr)
        sys.exit(1)
    return snowflake.connector.connect(
        account=os.environ["SNOWFLAKE_ACCOUNT"],
        user=os.environ["SNOWFLAKE_USER"],
        password=os.environ["SNOWFLAKE_PASSWORD"],
        warehouse=os.environ["SNOWFLAKE_WAREHOUSE"],
        database=os.environ["SNOWFLAKE_DATABASE"],
        schema=os.environ["SNOWFLAKE_SCHEMA"],
    )


def load(conn, csv_file, rows):
    cur = conn.cursor()
    try:
        cur.execute("TRUNCATE TABLE ACCOUNTS_STAGING")
        cur.execute(f"PUT file://{os.path.abspath(csv_file)} @%ACCOUNTS_STAGING")
        cur.execute(
            "COPY INTO ACCOUNTS_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO ACCOUNTS t USING ACCOUNTS_STAGING s
                ON t.account_id = s.account_id
            WHEN MATCHED THEN UPDATE SET
                t.account_name = s.account_name,
                t.account_type = s.account_type,
                t.base_currency = s.base_currency,
                t.status = s.status,
                t.opened_date = s.opened_date,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (account_id, account_name, account_type,
                 base_currency, status, opened_date)
            VALUES
                (s.account_id, s.account_name, s.account_type,
                 s.base_currency, s.status, s.opened_date)
        """)
        print(f"Loaded {len(rows)} accounts rows into ACCOUNTS "
              f"({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} accounts rows from {args.csv_file}.")
    if args.validate_only:
        return 0
    if args.dry_run:
        for row in rows:
            print(row)
        print(f"Dry run: would load {len(rows)} rows, no Snowflake calls made.")
        return 0
    conn = connect()
    try:
        load(conn, args.csv_file, rows)
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
