#!/usr/bin/env python3
"""Load bank statement balances for cash reconciliation.

The booked cash in CASH_BALANCES is what the warehouse thinks each
account holds. The bank statement is what the custodian bank says
the account actually holds. The two must agree before the NAV is
struck: a difference is a cash break — an unbooked fee, a settlement
that hit the bank but was never loaded, or a balance loaded against
the wrong account. This loader stages the statement file with
PUT/COPY into BANK_BALANCES_STAGING, then MERGEs it into
BANK_BALANCES on account_id + currency + statement_date, so
re-running a file updates rows instead of duplicating them. The
CASH_RECONCILIATION view in cash_recon_setup.sql then compares the
latest statement against the booked balances for the same date.

Usage:
    python3 cash_recon.py sample_bank_balances.csv
    python3 cash_recon.py bank_balances.csv --dry-run
    python3 cash_recon.py bank_balances.csv --validate-only

Run cash_recon_setup.sql once first to create the tables and the
CASH_RECONCILIATION view. Credentials come only from environment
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

BANK_BALANCE_FIELDS = [
    "account_id", "currency", "bank_balance", "statement_date",
]


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load bank statement balances into the Snowflake "
                    "custodian warehouse for cash reconciliation."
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
        if reader.fieldnames != BANK_BALANCE_FIELDS:
            raise ValueError(
                f"Expected columns {BANK_BALANCE_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in BANK_BALANCE_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        key = (row["account_id"], row["currency"], row["statement_date"])
        if key in seen:
            raise ValueError(f"Row {i}: duplicate bank balance {key}")
        seen.add(key)
        if len(row["currency"]) != 3 or not row["currency"].isalpha():
            raise ValueError(f"Row {i}: currency must be a 3-letter code")
        try:
            date.fromisoformat(row["statement_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: statement_date is not a valid YYYY-MM-DD date: "
                f"{row['statement_date']}"
            )
        try:
            balance = float(row["bank_balance"])
        except ValueError:
            raise ValueError(
                f"Row {i}: bank_balance is not a number: {row['bank_balance']}"
            )
        if not math.isfinite(balance):
            raise ValueError(f"Row {i}: bank_balance must be a finite number")
        # A negative bank_balance is allowed: it means the account is
        # overdrawn at the bank, which the reconciliation must show,
        # not hide.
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
        cur.execute("TRUNCATE TABLE BANK_BALANCES_STAGING")
        cur.execute(f"PUT file://{os.path.abspath(csv_file)} @%BANK_BALANCES_STAGING")
        cur.execute(
            "COPY INTO BANK_BALANCES_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO BANK_BALANCES t USING BANK_BALANCES_STAGING s
                ON t.account_id = s.account_id
                AND t.currency = s.currency
                AND t.statement_date = s.statement_date
            WHEN MATCHED THEN UPDATE SET
                t.bank_balance = s.bank_balance,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (account_id, currency, bank_balance, statement_date)
            VALUES
                (s.account_id, s.currency, s.bank_balance, s.statement_date)
        """)
        print(f"Loaded {len(rows)} bank_balances rows into BANK_BALANCES "
              f"({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} bank_balances rows from {args.csv_file}.")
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
