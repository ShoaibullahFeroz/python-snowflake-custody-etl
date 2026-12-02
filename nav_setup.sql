-- Snowflake NAV calculation for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql,
-- prices_setup.sql and cash_balances_setup.sql.
--
-- Net asset value per account and as-of date: each holding valued at
-- the latest close price on or before the as-of date, plus the latest
-- cash balance on or before that date. Holdings with no price on or
-- before the as-of date are listed as UNPRICED and left out of the
-- holdings value, so a missing price never silently inflates or
-- deflates the NAV — it shows up as a break to chase instead.
-- All prices and cash are in the account's base currency (USD here).

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Every holding valued at the latest close on or before its as-of
-- date, with unrealized gain or loss against cost basis. One row per
-- account, CUSIP and as-of date.
CREATE OR REPLACE VIEW POSITION_VALUATION AS
SELECT
    p.account_id,
    p.cusip,
    p.as_of_date,
    p.quantity,
    p.cost_basis,
    pr.close_price,
    pr.price_date AS price_as_of,
    p.quantity * pr.close_price AS market_value,
    p.quantity * pr.close_price - p.quantity * p.cost_basis AS unrealized_gain_loss,
    CASE
        WHEN pr.close_price IS NULL THEN 'UNPRICED'
        ELSE 'VALUED'
    END AS valuation_status
FROM POSITIONS p
LEFT JOIN PRICES pr
    ON pr.cusip = p.cusip
    AND pr.price_date = (
        SELECT MAX(price_date)
        FROM PRICES
        WHERE cusip = p.cusip
          AND price_date <= p.as_of_date
    );

-- NAV per account and as-of date: valued holdings plus cash.
-- Cash is the latest balance on or before the as-of date, summed
-- across currencies. A negative NAV means the account owes more
-- than it holds and needs a margin call review.
CREATE OR REPLACE VIEW ACCOUNT_NAV AS
SELECT
    v.account_id,
    v.as_of_date,
    SUM(v.market_value) AS holdings_value,
    COALESCE((
        SELECT SUM(c.cash_balance)
        FROM CASH_BALANCES c
        WHERE c.account_id = v.account_id
          AND c.as_of_date = (
              SELECT MAX(as_of_date)
              FROM CASH_BALANCES
              WHERE account_id = v.account_id
                AND as_of_date <= v.as_of_date
          )
    ), 0) AS cash_value,
    SUM(v.market_value) + COALESCE((
        SELECT SUM(c.cash_balance)
        FROM CASH_BALANCES c
        WHERE c.account_id = v.account_id
          AND c.as_of_date = (
              SELECT MAX(as_of_date)
              FROM CASH_BALANCES
              WHERE account_id = v.account_id
                AND as_of_date <= v.as_of_date
          )
    ), 0) AS nav,
    SUM(CASE WHEN v.valuation_status = 'UNPRICED' THEN 1 ELSE 0 END) AS unpriced_holdings
FROM POSITION_VALUATION v
GROUP BY v.account_id, v.as_of_date;

-- Latest NAV per account: the number the custody desk reports each
-- morning. One row per account, with the as-of date it was struck.
CREATE OR REPLACE VIEW LATEST_NAV AS
SELECT
    account_id,
    as_of_date,
    holdings_value,
    cash_value,
    nav,
    unpriced_holdings
FROM ACCOUNT_NAV
QUALIFY ROW_NUMBER() OVER (
    PARTITION BY account_id
    ORDER BY as_of_date DESC
) = 1;
