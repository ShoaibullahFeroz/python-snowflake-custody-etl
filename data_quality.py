#!/usr/bin/env python3
"""Data quality checks for the Snowflake custodian warehouse.

Runs after the daily loads (etl.py) and before the NAV is struck.
Each check is one SQL query that counts the rows breaking a rule:

    python3 data_quality.py
    python3 data_quality.py --dry-run
    python3 data_quality.py --check trades_unknown_cusip
    python3 data_quality.py --fail-on-warnings

A FAIL check means the warehouse has bad data and the NAV, P&L and
fails reports cannot be trusted until it is fixed. A WARN check
means something needs chasing (a missing price, an overdrawn
account) but the numbers already in the warehouse are still usable.
The script prints the SQL for a failing check so it can be run in
Snowsight to see the offending rows. Exit code is 1 when any FAIL
check finds rows, or when any WARN check finds rows and
--fail-on-warnings was given.

Credentials come only from environment variables, the same ones
etl.py uses:
    SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD,
    SNOWFLAKE_WAREHOUSE, SNOWFLAKE_DATABASE, SNOWFLAKE_SCHEMA
See .env.example.
"""

import argparse
import os
import sys

# name, severity (FAIL or WARN), what it means, SQL returning one count.
CHECKS = [
    (
        "duplicate_trade_ids",
        "FAIL",
        "same trade_id loaded twice (trade_id is the natural key)",
        """SELECT COUNT(*) FROM (
            SELECT trade_id FROM TRADES
            GROUP BY trade_id HAVING COUNT(*) > 1
        )""",
    ),
    (
        "trades_missing_values",
        "FAIL",
        "trade row with a required column empty",
        """SELECT COUNT(*) FROM TRADES
        WHERE trade_id IS NULL OR account_id IS NULL OR cusip IS NULL
            OR side IS NULL OR quantity IS NULL OR price IS NULL
            OR trade_date IS NULL OR settlement_date IS NULL
            OR settlement_cycle IS NULL""",
    ),
    (
        "trades_bad_amounts",
        "FAIL",
        "trade with quantity at or below zero, or a negative price",
        """SELECT COUNT(*) FROM TRADES
        WHERE quantity <= 0 OR price < 0""",
    ),
    (
        "trades_settlement_before_trade",
        "FAIL",
        "settlement date before the trade date",
        """SELECT COUNT(*) FROM TRADES
        WHERE settlement_date < trade_date""",
    ),
    (
        "trades_bad_codes",
        "FAIL",
        "side other than BUY/SELL or cycle other than T+1/T+2",
        """SELECT COUNT(*) FROM TRADES
        WHERE side NOT IN ('BUY', 'SELL')
            OR settlement_cycle NOT IN ('T+1', 'T+2')""",
    ),
    (
        "trades_unknown_cusip",
        "FAIL",
        "trade in a CUSIP that is not in SECURITIES",
        """SELECT COUNT(*) FROM TRADES t
        WHERE NOT EXISTS (
            SELECT 1 FROM SECURITIES s WHERE s.cusip = t.cusip
        )""",
    ),
    (
        "trades_oversold",
        "FAIL",
        "SELL for more shares than the account held on the trade date",
        """SELECT COUNT(*) FROM TRADES t
        WHERE t.side = 'SELL'
            AND t.quantity > COALESCE((
                SELECT p.quantity FROM POSITIONS p
                WHERE p.account_id = t.account_id
                    AND p.cusip = t.cusip
                    AND p.as_of_date <= t.trade_date
                ORDER BY p.as_of_date DESC
                LIMIT 1
            ), 0)""",
    ),
    (
        "duplicate_positions",
        "FAIL",
        "same account + CUSIP + as-of date loaded twice",
        """SELECT COUNT(*) FROM (
            SELECT account_id, cusip, as_of_date FROM POSITIONS
            GROUP BY account_id, cusip, as_of_date HAVING COUNT(*) > 1
        )""",
    ),
    (
        "positions_negative_cost",
        "FAIL",
        "position with a negative cost basis",
        """SELECT COUNT(*) FROM POSITIONS
        WHERE cost_basis < 0""",
    ),
    (
        "positions_unknown_cusip",
        "FAIL",
        "position in a CUSIP that is not in SECURITIES",
        """SELECT COUNT(*) FROM POSITIONS p
        WHERE NOT EXISTS (
            SELECT 1 FROM SECURITIES s WHERE s.cusip = p.cusip
        )""",
    ),
    (
        "positions_unpriced",
        "WARN",
        "holding with no close price on or before its as-of date, "
        "so it is left out of the NAV",
        """SELECT COUNT(*) FROM POSITIONS p
        WHERE NOT EXISTS (
            SELECT 1 FROM PRICES pr
            WHERE pr.cusip = p.cusip
                AND pr.price_date <= p.as_of_date
        )""",
    ),
    (
        "positions_stale_price",
        "WARN",
        "holding whose latest close is more than 7 days before its "
        "as-of date",
        """SELECT COUNT(*) FROM POSITIONS p
        WHERE EXISTS (
            SELECT 1 FROM PRICES pr
            WHERE pr.cusip = p.cusip
                AND pr.price_date <= p.as_of_date
        )
        AND (
            SELECT MAX(pr.price_date) FROM PRICES pr
            WHERE pr.cusip = p.cusip
                AND pr.price_date <= p.as_of_date
        ) < DATEADD(day, -7, p.as_of_date)""",
    ),
    (
        "duplicate_prices",
        "FAIL",
        "same CUSIP + price date loaded twice",
        """SELECT COUNT(*) FROM (
            SELECT cusip, price_date FROM PRICES
            GROUP BY cusip, price_date HAVING COUNT(*) > 1
        )""",
    ),
    (
        "prices_negative",
        "FAIL",
        "negative close price",
        """SELECT COUNT(*) FROM PRICES
        WHERE close_price < 0""",
    ),
    (
        "cash_overdrawn",
        "WARN",
        "account whose latest cash balance is negative",
        """SELECT COUNT(*) FROM CASH_POSITION
        WHERE cash_balance < 0""",
    ),
]

CHECKS_BY_NAME = {name: (severity, description, sql)
                  for name, severity, description, sql in CHECKS}


def parse_args():
    parser = argparse.ArgumentParser(
        description="Run data quality checks against the Snowflake "
                    "custodian warehouse."
    )
    parser.add_argument(
        "--check", choices=sorted(CHECKS_BY_NAME),
        help="Run one check by name instead of all of them")
    parser.add_argument(
        "--dry-run", action="store_true",
        help="Print the SQL for each check without touching Snowflake")
    parser.add_argument(
        "--fail-on-warnings", action="store_true",
        help="Exit 1 when a WARN check finds rows, not just on FAIL")
    return parser.parse_args()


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


def run_check(cur, name, severity, description, sql):
    cur.execute(sql)
    count = cur.fetchone()[0]
    if count == 0:
        print(f"PASS {name}: 0 rows — {description}")
        return "PASS"
    print(f"{severity} {name}: {count} rows — {description}")
    print(f"  SQL: {' '.join(sql.split())}")
    return severity


def main():
    args = parse_args()
    selected = [(args.check, *CHECKS_BY_NAME[args.check])] if args.check \
        else CHECKS
    if args.dry_run:
        for name, severity, description, sql in selected:
            print(f"-- {severity} {name}: {description}")
            print(sql.strip() + ";")
            print()
        print(f"Dry run: {len(selected)} checks, no Snowflake calls made.")
        return 0
    conn = connect()
    results = []
    try:
        cur = conn.cursor()
        try:
            for name, severity, description, sql in selected:
                results.append(run_check(cur, name, severity, description, sql))
        finally:
            cur.close()
    finally:
        conn.close()
    failed = results.count("FAIL")
    warned = results.count("WARN")
    print(f"{len(results)} checks: {results.count('PASS')} passed, "
          f"{failed} failed, {warned} warnings.")
    if failed or (warned and args.fail_on_warnings):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
