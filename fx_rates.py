#!/usr/bin/env python3
"""Load daily FX rates into the Snowflake custodian warehouse.

Cash balances arrive in the account's own currency (USD, EUR, ...),
but the NAV is struck in USD, so every non-USD balance needs a rate
before it can be added in. Each row is the USD value of one unit of
the currency on that date: EUR at 1.08 means 1 EUR = 1.08 USD, so a
EUR balance converts by multiplying by the rate. USD itself needs
no row — the CASH_IN_USD view in fx_rates_setup.sql treats it as 1.

Usage:
    python3 fx_rates.py sample_fx_rates.csv
    python3 fx_rates.py fx_rates.csv --dry-run
    python3 fx_rates.py fx_rates.csv --validate-only

The file is staged with PUT/COPY into FX_RATES_STAGING, then MERGEd
into FX_RATES on currency + rate_date, so re-running a file updates
rows instead of duplicating them. Run fx_rates_setup.sql once first
to create the tables and the CASH_IN_USD view.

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

FX_RATE_FIELDS = ["currency", "rate_date", "usd_rate"]


def fail(message):
    print(f"Error: {message}", file=sys.stderr)
    return 1


def parse_args():
    parser = argparse.ArgumentParser(
        description="Load daily FX rates (USD per unit) into the "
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
        if reader.fieldnames != FX_RATE_FIELDS:
            raise ValueError(
                f"Expected columns {FX_RATE_FIELDS}, got {reader.fieldnames}"
            )
        return list(reader)


def validate(rows):
    seen = set()
    for i, row in enumerate(rows, start=2):
        for field in FX_RATE_FIELDS:
            if row.get(field) in (None, ""):
                raise ValueError(f"Row {i}: missing {field}")
        key = (row["currency"], row["rate_date"])
        if key in seen:
            raise ValueError(f"Row {i}: duplicate FX rate {key}")
        seen.add(key)
        if len(row["currency"]) != 3 or not row["currency"].isalpha():
            raise ValueError(f"Row {i}: currency must be a 3-letter code")
        try:
            date.fromisoformat(row["rate_date"])
        except ValueError:
            raise ValueError(
                f"Row {i}: rate_date is not a valid YYYY-MM-DD date: "
                f"{row['rate_date']}"
            )
        try:
            rate = float(row["usd_rate"])
        except ValueError:
            raise ValueError(f"Row {i}: usd_rate is not a number: {row['usd_rate']}")
        if rate <= 0:
            raise ValueError(f"Row {i}: usd_rate must be positive")
        if row["currency"] == "USD" and rate != 1.0:
            raise ValueError(f"Row {i}: USD usd_rate must be 1.0, got {rate}")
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
        cur.execute("TRUNCATE TABLE FX_RATES_STAGING")
        cur.execute(f"PUT file://{os.path.abspath(csv_file)} @%FX_RATES_STAGING")
        cur.execute(
            "COPY INTO FX_RATES_STAGING FILE_FORMAT = "
            "(TYPE = CSV SKIP_HEADER = 1 FIELD_OPTIONALLY_ENCLOSED_BY = '\"')"
        )
        cur.execute("""
            MERGE INTO FX_RATES t USING FX_RATES_STAGING s
                ON t.currency = s.currency
                AND t.rate_date = s.rate_date
            WHEN MATCHED THEN UPDATE SET
                t.usd_rate = s.usd_rate,
                t.loaded_at = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (currency, rate_date, usd_rate)
            VALUES
                (s.currency, s.rate_date, s.usd_rate)
        """)
        print(f"Loaded {len(rows)} fx_rates rows into FX_RATES "
              f"({cur.rowcount} rows merged).")
    finally:
        cur.close()


def main():
    args = parse_args()
    try:
        rows = validate(read_rows(args.csv_file))
    except (FileNotFoundError, ValueError) as exc:
        return fail(str(exc))
    print(f"Validated {len(rows)} fx_rates rows from {args.csv_file}.")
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
