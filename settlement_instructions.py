#!/usr/bin/env python3
"""Load standing settlement instructions (SSI) for the custody warehouse.

A trade can be booked and still fail to settle if the custodian has
no standing settlement instruction telling the depository which
account to deliver to or receive from. This loader stages the SSI
file with PUT/COPY into SETTLEMENT_INSTRUCTIONS_STAGING, then MERGEs
it into SETTLEMENT_INSTRUCTIONS on account_id + depository +
currency + effective_date, so a new instruction supersedes the old
one from its effective date and re-running a file updates rows
instead of duplicating them. The ACCOUNTS_WITHOUT_SSI view in
settlement_instructions_setup.sql then lists every account that has
traded but has no active instruction, so the gap is closed before
the next settlement date instead of after a fail.

Usage:
    python3 settlement_instructions.py sample_settlement_instructions.csv
    python3 settlement_instructions.py ssi.csv --dry-run
    python3 settlement_instructions.py ssi.csv --validate-only

Run settlement_instructions_setup.sql once first to create the
tables and views. Credentials come only from environment variables,
the same ones etl.py uses:
    SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD,
    SNOWFLAKE_WAREHOUSE, SNOWFLAKE_DATABASE, SNOWFLAKE_SCHEMA
See .env.example.
"""

import argparse
import csv
import os
import sys
from datetime import date

SSI_FIELDS = [
    "account_id", "depository", "settlement_account",
    "currency", "status", "effective_date",
]

DEPOSITORIES = {"DTC", "FEDWIRE", "EUROCLEAR", "CLEARSTREAM"}
SSI_STATUSES = {"ACTIVE", "INACTIVE"}


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load standing settlement instructions into the "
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
        if reader.fieldnames != SSI_FIELDS:
            raise ValueError(
                f"Expected columns {SSI_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in SSI_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        key = (row["account_id"], row["depository"],
               row["currency"], row["effective_date"])
        if key in seen:
            raise ValueError(
                f"Row {i}: duplicate instruction for account "
                f"{row['account_id']}, {row['depository']}, "
                f"{row['currency']} effective {row['effective_date']}"
            )
        seen.add(key)
        if row["depository"] not in DEPOSITORIES:
            raise ValueError(
                f"Row {i}: depository must be one of "
                f"{sorted(DEPOSITORIES)}, got {row['depository']}"
            )
        if row["status"] not in SSI_STATUSES:
            raise ValueError(
                f"Row {i}: status must be one of "
                f"{sorted(SSI_STATUSES)}, got {row['status']}"
            )
        currency = row["currency"]
        if len(currency) != 3 or not currency.isalpha() or not currency.isupper():
            raise ValueError(
                f"Row {i}: currency must be a 3-letter uppercase "
                f"code, got {currency}"
            )
        try:
            date.fromisoformat(row["effective_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: effective_date is not a valid YYYY-MM-DD "
                f"date: {row['effective_date']}"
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
        cur.execute("TRUNCATE TABLE SETTLEMENT_INSTRUCTIONS_STAGING")
        cur.execute(
            f"PUT file://{os.path.abspath(csv_file)} "
            f"@%SETTLEMENT_INSTRUCTIONS_STAGING"
        )
        cur.execute(
            "COPY INTO SETTLEMENT_INSTRUCTIONS_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO SETTLEMENT_INSTRUCTIONS t
            USING SETTLEMENT_INSTRUCTIONS_STAGING s
                ON t.account_id = s.account_id
                AND t.depository = s.depository
                AND t.currency = s.currency
                AND t.effective_date = s.effective_date
            WHEN MATCHED THEN UPDATE SET
                t.settlement_account = s.settlement_account,
                t.status = s.status,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (account_id, depository, settlement_account,
                 currency, status, effective_date)
            VALUES
                (s.account_id, s.depository, s.settlement_account,
                 s.currency, s.status, s.effective_date)
        """)
        print(f"Loaded {len(rows)} settlement instruction rows into "
              f"SETTLEMENT_INSTRUCTIONS ({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} settlement instruction rows "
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
