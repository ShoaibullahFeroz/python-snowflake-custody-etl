#!/usr/bin/env python3
"""Load the custodian cash ledger (cash movements) for the warehouse.

A cash balance on its own only says where an account ended up.
The movements behind it -- deposits, withdrawals, trade
settlements, dividend and coupon income, fees, tax and interest --
say why it moved. This loader stages the movements file with
PUT/COPY into CASH_MOVEMENTS_STAGING, then MERGEs it into
CASH_MOVEMENTS on movement_id, so re-running a file updates rows
instead of duplicating them. The amount is always positive; the
direction comes from movement_type, and the views in
cash_movements_setup.sql apply the sign. The
CASH_MOVEMENT_RECONCILIATION view then checks that the net signed
movements between two balance snapshots explain the change in
CASH_BALANCES, so a balance that moved for no booked reason is
flagged BREAK instead of being taken on trust.

Usage:
    python3 cash_movements.py sample_cash_movements.csv
    python3 cash_movements.py movements.csv --dry-run
    python3 cash_movements.py movements.csv --validate-only

Run cash_movements_setup.sql once first to create the tables and
views. Credentials come only from environment variables, the same
ones etl.py uses:
    SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD,
    SNOWFLAKE_WAREHOUSE, SNOWFLAKE_DATABASE, SNOWFLAKE_SCHEMA
See .env.example.
"""

import argparse
import csv
import os
import sys
from datetime import date

MOVEMENT_FIELDS = [
    "movement_id", "account_id", "currency", "movement_type",
    "amount", "value_date", "reference",
]

# Cash in adds to the balance, cash out draws it down. The views
# use the same split to sign each movement.
CASH_IN_TYPES = {"DEPOSIT", "SETTLEMENT_SELL", "DIVIDEND",
                 "COUPON", "INTEREST"}
CASH_OUT_TYPES = {"WITHDRAWAL", "SETTLEMENT_BUY", "FEE", "TAX"}
MOVEMENT_TYPES = CASH_IN_TYPES | CASH_OUT_TYPES


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load custodian cash movements into the "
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
        if reader.fieldnames != MOVEMENT_FIELDS:
            raise ValueError(
                f"Expected columns {MOVEMENT_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in MOVEMENT_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        if row["movement_id"] in seen:
            raise ValueError(
                f"Row {i}: duplicate movement_id {row['movement_id']}"
            )
        seen.add(row["movement_id"])
        if row["movement_type"] not in MOVEMENT_TYPES:
            raise ValueError(
                f"Row {i}: movement_type must be one of "
                f"{sorted(MOVEMENT_TYPES)}, got {row['movement_type']}"
            )
        currency = row["currency"]
        if len(currency) != 3 or not currency.isalpha() or not currency.isupper():
            raise ValueError(
                f"Row {i}: currency must be a 3-letter uppercase "
                f"code, got {currency}"
            )
        try:
            amount = float(row["amount"])
        except ValueError:
            raise ValueError(
                f"Row {i}: amount is not a number: {row['amount']}"
            )
        if amount <= 0:
            raise ValueError(
                f"Row {i}: amount must be positive, the direction "
                f"comes from movement_type, got {row['amount']}"
            )
        try:
            date.fromisoformat(row["value_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: value_date is not a valid YYYY-MM-DD "
                f"date: {row['value_date']}"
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
        cur.execute("TRUNCATE TABLE CASH_MOVEMENTS_STAGING")
        cur.execute(
            f"PUT file://{os.path.abspath(csv_file)} "
            f"@%CASH_MOVEMENTS_STAGING"
        )
        cur.execute(
            "COPY INTO CASH_MOVEMENTS_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO CASH_MOVEMENTS t
            USING CASH_MOVEMENTS_STAGING s
                ON t.movement_id = s.movement_id
            WHEN MATCHED THEN UPDATE SET
                t.account_id = s.account_id,
                t.currency = s.currency,
                t.movement_type = s.movement_type,
                t.amount = s.amount,
                t.value_date = s.value_date,
                t.reference = s.reference,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (movement_id, account_id, currency, movement_type,
                 amount, value_date, reference)
            VALUES
                (s.movement_id, s.account_id, s.currency,
                 s.movement_type, s.amount, s.value_date, s.reference)
        """)
        print(f"Loaded {len(rows)} cash movement rows into "
              f"CASH_MOVEMENTS ({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} cash movement rows "
          f"from {args.csv_file}.")
    if args.validate_only:
        return 0
    if args.dry_run:
        for row in rows:
            sign = 1 if row["movement_type"] in CASH_IN_TYPES else -1
            print({**row, "signed_amount": sign * float(row["amount"])})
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
