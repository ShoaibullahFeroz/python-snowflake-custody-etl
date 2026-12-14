-- Snowflake exposure and concentration reporting for the custodian
-- warehouse. Run in Snowsight or with snowsql after
-- snowflake_setup.sql, prices_setup.sql and nav_setup.sql.
--
-- The NAV says what an account is worth; exposure says what that
-- worth is riding on. ACCOUNT_EXPOSURE breaks each account's valued
-- holdings down by asset class, and HOLDING_CONCENTRATION flags any
-- single CUSIP that makes up a quarter or more of the account's
-- valued holdings, so an over-concentrated account is caught before
-- the morning report goes out, not after a price move.
--
-- Only valued holdings count toward the percentages: a holding with
-- no close price is UNPRICED in POSITION_VALUATION and has no market
-- value to weigh. Unpriced holdings are counted per asset class so
-- the gap is visible instead of silently shrinking the denominator.
-- A holding whose CUSIP has no SECURITIES row is grouped under
-- UNMAPPED rather than dropped -- it still has market value at risk,
-- and UNMAPPED_CUSIPS lists it as a break to chase.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Valued holdings per account, as-of date and asset class, with the
-- class's share of the account's total valued holdings that day.
-- One row per account, as-of date and asset class.
CREATE OR REPLACE VIEW ACCOUNT_EXPOSURE AS
SELECT
    v.account_id,
    v.as_of_date,
    COALESCE(s.asset_class, 'UNMAPPED') AS asset_class,
    COUNT(*) AS holdings,
    SUM(CASE WHEN v.valuation_status = 'UNPRICED' THEN 1 ELSE 0 END)
        AS unpriced_holdings,
    SUM(v.market_value) AS market_value,
    ROUND(
        100 * SUM(v.market_value)
        / NULLIF(SUM(SUM(v.market_value)) OVER (
            PARTITION BY v.account_id, v.as_of_date
        ), 0),
        2
    ) AS pct_of_holdings
FROM POSITION_VALUATION v
LEFT JOIN SECURITIES s
    ON s.cusip = v.cusip
GROUP BY v.account_id, v.as_of_date, COALESCE(s.asset_class, 'UNMAPPED');

-- Every valued holding as a share of its account's valued holdings
-- that day. CONCENTRATED at 25% or more of the account in one CUSIP,
-- WATCH at 10% or more. The custody desk reviews CONCENTRATED rows
-- before the NAV is reported: one bad close or one halted name moves
-- the whole account.
CREATE OR REPLACE VIEW HOLDING_CONCENTRATION AS
SELECT
    v.account_id,
    v.as_of_date,
    v.cusip,
    s.ticker,
    COALESCE(s.asset_class, 'UNMAPPED') AS asset_class,
    v.quantity,
    v.market_value,
    ROUND(
        100 * v.market_value
        / NULLIF(SUM(v.market_value) OVER (
            PARTITION BY v.account_id, v.as_of_date
        ), 0),
        2
    ) AS pct_of_holdings,
    CASE
        WHEN 100 * v.market_value
            / NULLIF(SUM(v.market_value) OVER (
                PARTITION BY v.account_id, v.as_of_date
            ), 0) >= 25 THEN 'CONCENTRATED'
        WHEN 100 * v.market_value
            / NULLIF(SUM(v.market_value) OVER (
                PARTITION BY v.account_id, v.as_of_date
            ), 0) >= 10 THEN 'WATCH'
        ELSE 'OK'
    END AS concentration_status
FROM POSITION_VALUATION v
LEFT JOIN SECURITIES s
    ON s.cusip = v.cusip
WHERE v.valuation_status = 'VALUED';
