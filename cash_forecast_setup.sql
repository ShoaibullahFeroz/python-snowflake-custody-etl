-- Snowflake settlement cash forecast for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql,
-- corporate_actions_setup.sql and cash_balances_setup.sql.
--
-- A buy is not paid for on trade date, it is paid for on settlement
-- date, so an account can look funded today and still be short when
-- its buys settle. SETTLEMENT_CASH_FLOWS lists every upcoming cash
-- movement: buys as cash out, sells and dividend / coupon income as
-- cash in. ACCOUNT_CASH_FORECAST nets the next 7 days of those flows
-- against the latest cash balance per account and currency and flags
-- any account projected to go below zero as SHORTFALL, so the cash
-- can be chased before settlement day instead of after a fail.
-- Overdue settlements are not forecast here: they are already fails
-- and belong in SETTLEMENT_FAILS (settlement_fails_setup.sql).

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Upcoming cash movements, one row per trade settlement or income
-- payment. Trade currency comes from the security master file; a
-- CUSIP with no SECURITIES row is treated as USD and also shows up
-- in UNMAPPED_CUSIPS. signed_amount is negative for cash out and
-- positive for cash in.
CREATE OR REPLACE VIEW SETTLEMENT_CASH_FLOWS AS
SELECT
    t.account_id,
    COALESCE(s.currency, 'USD') AS currency,
    t.settlement_date AS flow_date,
    CASE WHEN t.side = 'BUY' THEN 'BUY_SETTLEMENT'
         ELSE 'SELL_SETTLEMENT' END AS flow_type,
    t.trade_id AS reference_id,
    t.cusip,
    CASE WHEN t.side = 'BUY' THEN -t.quantity * t.price
         ELSE t.quantity * t.price END AS signed_amount
FROM TRADES t
LEFT JOIN SECURITIES s
    ON s.cusip = t.cusip
WHERE t.settlement_date >= CURRENT_DATE()
UNION ALL
SELECT
    account_id,
    currency,
    pay_date AS flow_date,
    'INCOME' AS flow_type,
    action_id AS reference_id,
    cusip,
    income_due AS signed_amount
FROM INCOME_DUE
WHERE pay_date >= CURRENT_DATE();

-- Projected cash per account and currency over the next 7 days:
-- latest balance plus upcoming buy settlements (out), sell
-- settlements (in) and income (in). An account with flows due but
-- no cash balance loaded is flagged NO_CASH_BALANCE rather than
-- projected from zero, and a projected balance below zero is a
-- SHORTFALL to fund before those buys settle.
CREATE OR REPLACE VIEW ACCOUNT_CASH_FORECAST AS
WITH upcoming AS (
    SELECT
        account_id,
        currency,
        SUM(CASE WHEN flow_type = 'BUY_SETTLEMENT'
                 THEN signed_amount ELSE 0 END) AS buy_settlements,
        SUM(CASE WHEN flow_type = 'SELL_SETTLEMENT'
                 THEN signed_amount ELSE 0 END) AS sell_settlements,
        SUM(CASE WHEN flow_type = 'INCOME'
                 THEN signed_amount ELSE 0 END) AS income_due,
        SUM(signed_amount) AS net_cash_flow,
        MIN(flow_date) AS next_flow_date
    FROM SETTLEMENT_CASH_FLOWS
    WHERE flow_date <= DATEADD(day, 7, CURRENT_DATE())
    GROUP BY account_id, currency
),
account_keys AS (
    SELECT account_id, currency FROM CASH_POSITION
    UNION
    SELECT account_id, currency FROM upcoming
)
SELECT
    k.account_id,
    k.currency,
    c.cash_balance AS latest_cash_balance,
    c.as_of_date AS cash_as_of,
    COALESCE(u.buy_settlements, 0) AS buy_settlements_7d,
    COALESCE(u.sell_settlements, 0) AS sell_settlements_7d,
    COALESCE(u.income_due, 0) AS income_due_7d,
    COALESCE(u.net_cash_flow, 0) AS net_cash_flow_7d,
    u.next_flow_date,
    CASE
        WHEN c.cash_balance IS NULL THEN NULL
        ELSE c.cash_balance + COALESCE(u.net_cash_flow, 0)
    END AS projected_cash_balance,
    CASE
        WHEN c.cash_balance IS NULL THEN 'NO_CASH_BALANCE'
        WHEN c.cash_balance + COALESCE(u.net_cash_flow, 0) < 0
            THEN 'SHORTFALL'
        ELSE 'OK'
    END AS status
FROM account_keys k
LEFT JOIN CASH_POSITION c
    ON c.account_id = k.account_id
    AND c.currency = k.currency
LEFT JOIN upcoming u
    ON u.account_id = k.account_id
    AND u.currency = k.currency;
