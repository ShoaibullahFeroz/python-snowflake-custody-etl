-- Snowflake cash-balances setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql.
-- The Python loader (etl.py cash_balances) uses the same tables
-- and MERGE. Cash balances are the settlement account for every
-- trade: buys draw cash down, sells and income add cash in, so the
-- CASH_POSITION view joins the latest balance per account and
-- currency and flags any account that is overdrawn.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every run,
-- so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE CASH_BALANCES_STAGING (
    account_id   VARCHAR(20)   NOT NULL,
    currency     VARCHAR(3)    NOT NULL,
    cash_balance NUMBER(18,2)  NOT NULL,
    as_of_date   DATE          NOT NULL
);

-- Target table. account_id + currency + as_of_date is the natural
-- key: re-running the same file updates existing rows instead of
-- duplicating them. cash_balance may be negative: a negative
-- balance means the account is overdrawn and owes the custodian.
CREATE TABLE IF NOT EXISTS CASH_BALANCES (
    account_id   VARCHAR(20)   NOT NULL,
    currency     VARCHAR(3)    NOT NULL,
    cash_balance NUMBER(18,2)  NOT NULL,
    as_of_date   DATE          NOT NULL,
    loaded_at    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_cash_balances PRIMARY KEY (account_id, currency, as_of_date)
);

-- The same MERGE the Python loader runs for cash balances. Useful to
-- re-run by hand if a load was staged but not merged.
MERGE INTO CASH_BALANCES t USING CASH_BALANCES_STAGING s
    ON t.account_id = s.account_id
    AND t.currency = s.currency
    AND t.as_of_date = s.as_of_date
WHEN MATCHED THEN UPDATE SET
    t.cash_balance = s.cash_balance,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (account_id, currency, cash_balance, as_of_date)
VALUES
    (s.account_id, s.currency, s.cash_balance, s.as_of_date);

-- Latest cash position per account and currency, with an overdraft
-- flag. A custodian checks this before settling new trades: an
-- OVERDRAWN account has no cash to fund a buy.
CREATE OR REPLACE VIEW CASH_POSITION AS
SELECT
    account_id,
    currency,
    cash_balance,
    as_of_date,
    CASE
        WHEN cash_balance < 0 THEN 'OVERDRAWN'
        ELSE 'OK'
    END AS status
FROM CASH_BALANCES
QUALIFY ROW_NUMBER() OVER (
    PARTITION BY account_id, currency
    ORDER BY as_of_date DESC
) = 1;
