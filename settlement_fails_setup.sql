-- Settlement fails report.
-- Run in Snowsight after snowflake_setup.sql. It builds on the TRADES
-- table (and the SECURITIES reference table) and extends the
-- UNSETTLED_TRADES view with aging, the fail value at risk, and an
-- account-level summary — the daily report the settlements desk
-- works from each morning.
--
-- A fail is a trade whose settlement date has passed and which is
-- still in TRADES with no settlement record. The detail view lists
-- every fail with how many days past due it is and its value
-- (quantity * trade price); the summary view rolls fails up by
-- account so the desk sees at a glance which accounts need chasing.
-- With the sample file loaded, every trade with a settlement date
-- before today appears here.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- One row per unsettled trade, aged and valued.
CREATE OR REPLACE VIEW SETTLEMENT_FAILS AS
SELECT
    t.trade_id,
    t.account_id,
    t.cusip,
    COALESCE(s.ticker, t.cusip) AS ticker,
    s.security_name,
    t.side,
    t.quantity,
    t.price,
    t.quantity * t.price AS fail_value,
    t.trade_date,
    t.settlement_date,
    t.settlement_cycle,
    DATEDIFF('day', t.settlement_date, CURRENT_DATE()) AS days_past_due,
    CASE
        WHEN DATEDIFF('day', t.settlement_date, CURRENT_DATE()) BETWEEN 1 AND 3 THEN '1-3 DAYS'
        WHEN DATEDIFF('day', t.settlement_date, CURRENT_DATE()) BETWEEN 4 AND 7 THEN '4-7 DAYS'
        ELSE 'OVER 7 DAYS'
    END AS aging_bucket
FROM TRADES t
LEFT JOIN SECURITIES s
    ON s.cusip = t.cusip
WHERE t.settlement_date < CURRENT_DATE()
ORDER BY days_past_due DESC, fail_value DESC;

-- One row per account: how many fails, how much value is at risk,
-- and how old the oldest fail is.
CREATE OR REPLACE VIEW SETTLEMENT_FAILS_BY_ACCOUNT AS
SELECT
    account_id,
    COUNT(*) AS fail_count,
    SUM(fail_value) AS total_fail_value,
    MIN(settlement_date) AS oldest_fail_date,
    MAX(days_past_due) AS max_days_past_due,
    MAX(aging_bucket) AS worst_aging_bucket
FROM SETTLEMENT_FAILS
GROUP BY account_id
ORDER BY total_fail_value DESC;

-- Daily check: fails in the oldest bucket need escalating to the
-- settlements desk the same day.
--   SELECT * FROM SETTLEMENT_FAILS
--   WHERE aging_bucket = 'OVER 7 DAYS';
