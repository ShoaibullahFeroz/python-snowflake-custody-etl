-- Snowflake FX-rates setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql and
-- cash_balances_setup.sql. The Python loader (fx_rates.py) uses the
-- same tables and MERGE.
--
-- Cash balances arrive in the account's own currency, but the NAV is
-- struck in USD: a EUR balance cannot just be added to a USD one.
-- usd_rate is the USD value of one unit of the currency, so EUR at
-- 1.08 means 1 EUR = 1.08 USD and a balance converts by multiplying.
-- USD needs no row; CASH_IN_USD treats it as a rate of 1.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The loader truncates and reloads this on every
-- run, so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE FX_RATES_STAGING (
    currency  VARCHAR(3)     NOT NULL,
    rate_date DATE           NOT NULL,
    usd_rate  NUMBER(18, 8)  NOT NULL
);

-- Target table. currency + rate_date is the natural key: re-running
-- the same file updates existing rows instead of duplicating them.
CREATE TABLE IF NOT EXISTS FX_RATES (
    currency  VARCHAR(3)     NOT NULL,
    rate_date DATE           NOT NULL,
    usd_rate  NUMBER(18, 8)  NOT NULL,
    loaded_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_fx_rates PRIMARY KEY (currency, rate_date)
);

-- The same MERGE the Python loader runs. Useful to re-run by hand if
-- a load was staged but not merged.
MERGE INTO FX_RATES t USING FX_RATES_STAGING s
    ON t.currency = s.currency
    AND t.rate_date = s.rate_date
WHEN MATCHED THEN UPDATE SET
    t.usd_rate = s.usd_rate,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (currency, rate_date, usd_rate)
VALUES
    (s.currency, s.rate_date, s.usd_rate);

-- Latest cash balance per account and currency, converted to USD at
-- the latest FX rate on or before the balance's as-of date. A
-- non-USD balance with no rate on or before that date is flagged
-- MISSING_FX_RATE and its cash_usd is left NULL rather than valued
-- at zero, so it shows up as a break to chase before the NAV is
-- struck instead of silently understating it.
CREATE OR REPLACE VIEW CASH_IN_USD AS
SELECT
    c.account_id,
    c.currency,
    c.cash_balance,
    c.as_of_date,
    CASE
        WHEN c.currency = 'USD' THEN 1
        ELSE fx.usd_rate
    END AS usd_rate,
    fx.rate_date AS rate_as_of,
    CASE
        WHEN c.currency = 'USD' THEN c.cash_balance
        ELSE c.cash_balance * fx.usd_rate
    END AS cash_usd,
    CASE
        WHEN c.currency <> 'USD' AND fx.usd_rate IS NULL
            THEN 'MISSING_FX_RATE'
        ELSE 'CONVERTED'
    END AS fx_status
FROM CASH_POSITION c
LEFT JOIN FX_RATES fx
    ON fx.currency = c.currency
    AND fx.rate_date = (
        SELECT MAX(rate_date)
        FROM FX_RATES
        WHERE currency = c.currency
          AND rate_date <= c.as_of_date
    );

-- Total cash per account in USD: the cash leg that belongs in the
-- NAV. unconverted_balances counts balances left out of the total
-- for want of an FX rate; it must be zero before the NAV is struck.
CREATE OR REPLACE VIEW ACCOUNT_CASH_USD AS
SELECT
    account_id,
    SUM(cash_usd) AS cash_usd,
    SUM(CASE WHEN fx_status = 'MISSING_FX_RATE' THEN 1 ELSE 0 END)
        AS unconverted_balances
FROM CASH_IN_USD
GROUP BY account_id;
