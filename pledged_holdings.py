#!/usr/bin/env python3
"""Load pledged and segregated holdings for the custody warehouse.

A booked position is not all free to sell or deliver. Part of it may
be pledged as margin collateral, delivered under a repo, out on
securities loan, or segregated as client assets that must not be
touched. The warehouse needs that split before anyone promises a
delivery against the full quantity: free quantity is booked quantity
minus pledged quantity, and a pledge larger than the position is a
break, not a rounding difference. This loader stages the pledge
file with PUT/COPY into PLEDGED_HOLDINGS_STAGING, then MERGEs it
into PLEDGED_HOLDINGS on account_id + cusip + pledge_reason +
counterparty + as_of_date, so re-running a file updates rows
instead of duplicating them. The FREE_HOLDINGS view in
pledged_holdings_setup.sql then works out the free quantity per
holding and flags OVER_PLEDGED and NO_POSITION rows.

Usage:
    python3 pledged_holdings.py sample_pledged_holdings.csv
    python3 pledged_holdings.py pledged_holdings.csv --dry-run
    python3 pledged_holdings.py pledged_holdings.csv --validate-only

Run pledged_holdings_setup.sql once first to create the tables and
the FREE_HOLDINGS view. Credentials come only from environment
variables, the same ones etl.py uses:
    SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD,
    SNOWFLAKE_WAREHOUSE, SNOWFLAKE_DATABASE, SNOWFLAKE_SCHEMA
See .env.example.
"""

import argparse
import csv
import math
import os
import sys
from datetime import date

PLEDGED_HOLDING_FIELDS = [
    "account_id", "cusip", "pledged_quantity", "pledge_reason",
    "counterparty", "as_of_date",
]

PLEDGE_REASONS = {"MARGIN", "REPO", "SECURITIES_LENDING", "SEGREGATED"}


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load pledged and segregated holdings into the "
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
        if reader.fieldnames != PLEDGED_HOLDING_FIELDS:
            raise ValueError(
                f"Expected columns {PLEDGED_HOLDING_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in PLEDGED_HOLDING_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        key = (row["account_id"], row["cusip"], row["pledge_reason"],
               row["counterparty"], row["as_of_date"])
        if key in seen:
            raise ValueError(f"Row {i}: duplicate pledged holding {key}")
        seen.add(key)
        if len(row["cusip"]) != 9 or not row["cusip"].isalnum():
            raise ValueError(f"Row {i}: cusip must be 9 alphanumeric characters")
        if row["pledge_reason"] not in PLEDGE_REASONS:
            raise ValueError(
                f"Row {i}: pledge_reason must be one of "
                f"{sorted(PLEDGE_REASONS)}, got {row['pledge_reason']}"
            )
        try:
            date.fromisoformat(row["as_of_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: as_of_date is not a valid YYYY-MM-DD date: "
                f"{row['as_of_date']}"
            )
        try:
            quantity = float(row["pledged_quantity"])
        except ValueError:
            raise ValueError(
                f"Row {i}: pledged_quantity is not a number: "
                f"{row['pledged_quantity']}"
            )
        if not math.isfinite(quantity):
            raise ValueError(f"Row {i}: pledged_quantity must be a finite number")
        if quantity <= 0:
            raise ValueError(
                f"Row {i}: pledged_quantity must be positive; a released "
                f"pledge is removed from the file, not loaded as zero"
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
        cur.execute("TRUNCATE TABLE PLEDGED_HOLDINGS_STAGING")
        cur.execute(f"PUT file://{os.path.abspath(csv_file)} @%PLEDGED_HOLDINGS_STAGING")
        cur.execute(
            "COPY INTO PLEDGED_HOLDINGS_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO PLEDGED_HOLDINGS t USING PLEDGED_HOLDINGS_STAGING s
                ON t.account_id = s.account_id
                AND t.cusip = s.cusip
                AND t.pledge_reason = s.pledge_reason
                AND t.counterparty = s.counterparty
                AND t.as_of_date = s.as_of_date
            WHEN MATCHED THEN UPDATE SET
                t.pledged_quantity = s.pledged_quantity,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (account_id, cusip, pledged_quantity, pledge_reason,
                 counterparty, as_of_date)
            VALUES
                (s.account_id, s.cusip, s.pledged_quantity, s.pledge_reason,
                 s.counterparty, s.as_of_date)
        """)
        print(f"Loaded {len(rows)} pledged_holdings rows into PLEDGED_HOLDINGS "
              f"({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} pledged_holdings rows from {args.csv_file}.")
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
