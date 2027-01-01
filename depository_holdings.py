#!/usr/bin/env python3
"""Load where each holding physically sits, by depository.

A booked position says how much an account holds; it does not say
where the securities are. In custody the same holding can be split
across depositories -- DTC for US equities, Fedwire for Treasuries,
Euroclear or Clearstream for international paper -- and a delivery
can only be made from the depository where the shares actually sit.
This loader stages the depository holdings file with PUT/COPY into
DEPOSITORY_HOLDINGS_STAGING, then MERGEs it into
DEPOSITORY_HOLDINGS on account + CUSIP + depository + as-of date,
so re-running a file updates rows instead of duplicating them. The
DEPOSITORY_RECONCILIATION view in depository_holdings_setup.sql
then checks that the depository quantities add back to the booked
position for the same date, so shares booked but held nowhere --
or held at a depository but never booked -- are flagged BREAK
instead of being discovered on settlement day.

Usage:
    python3 depository_holdings.py sample_depository_holdings.csv
    python3 depository_holdings.py holdings.csv --dry-run
    python3 depository_holdings.py holdings.csv --validate-only

Run depository_holdings_setup.sql once first to create the tables
and views. Credentials come only from environment variables, the
same ones etl.py uses:
    SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD,
    SNOWFLAKE_WAREHOUSE, SNOWFLAKE_DATABASE, SNOWFLAKE_SCHEMA
See .env.example.
"""

import argparse
import csv
import os
import sys
from datetime import date

HOLDING_FIELDS = [
    "account_id", "cusip", "depository", "quantity", "as_of_date",
]

# The depositories settlement_instructions.py already knows about,
# so a holding cannot sit somewhere the account cannot settle.
DEPOSITORIES = {"DTC", "FEDWIRE", "EUROCLEAR", "CLEARSTREAM"}


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load depository holdings into the Snowflake "
                    "custodian warehouse."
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
        if reader.fieldnames != HOLDING_FIELDS:
            raise ValueError(
                f"Expected columns {HOLDING_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in HOLDING_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        key = (row["account_id"], row["cusip"], row["depository"],
               row["as_of_date"])
        if key in seen:
            raise ValueError(
                f"Row {i}: duplicate account + CUSIP + depository + "
                f"as-of date {key}"
            )
        seen.add(key)
        if len(row["cusip"]) != 9:
            raise ValueError(
                f"Row {i}: cusip must be 9 characters, "
                f"got {row['cusip']}"
            )
        if row["depository"] not in DEPOSITORIES:
            raise ValueError(
                f"Row {i}: depository must be one of "
                f"{sorted(DEPOSITORIES)}, got {row['depository']}"
            )
        try:
            quantity = float(row["quantity"])
        except ValueError:
            raise ValueError(
                f"Row {i}: quantity is not a number: {row['quantity']}"
            )
        if quantity < 0:
            raise ValueError(
                f"Row {i}: quantity cannot be negative, a depository "
                f"cannot hold less than nothing, got {row['quantity']}"
            )
        try:
            date.fromisoformat(row["as_of_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: as_of_date is not a valid YYYY-MM-DD "
                f"date: {row['as_of_date']}"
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
        cur.execute("TRUNCATE TABLE DEPOSITORY_HOLDINGS_STAGING")
        cur.execute(
            f"PUT file://{os.path.abspath(csv_file)} "
            f"@%DEPOSITORY_HOLDINGS_STAGING"
        )
        cur.execute(
            "COPY INTO DEPOSITORY_HOLDINGS_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO DEPOSITORY_HOLDINGS t
            USING DEPOSITORY_HOLDINGS_STAGING s
                ON t.account_id = s.account_id
                AND t.cusip = s.cusip
                AND t.depository = s.depository
                AND t.as_of_date = s.as_of_date
            WHEN MATCHED THEN UPDATE SET
                t.quantity = s.quantity,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (account_id, cusip, depository, quantity, as_of_date)
            VALUES
                (s.account_id, s.cusip, s.depository,
                 s.quantity, s.as_of_date)
        """)
        print(f"Loaded {len(rows)} depository holding rows into "
              f"DEPOSITORY_HOLDINGS ({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} depository holding rows "
          f"from {args.csv_file}.")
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
