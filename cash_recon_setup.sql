-- Snowflake cash reconciliation setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after cash_balances_setup.sql.
-- The Python loader (cash_recon.py) uses the same tables and MERGE.
-- CASH_BALANCES is the booked cash; BANK_BALANCES is the cash the
-- custodian bank reports on its statement. The CASH_RECONCILIATION
-- view compares the two for the latest statement date, because a
-- NAV struck on cash the bank does not hold is wrong cash.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every run,
-- so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE BANK_BALANCES_STAGING (
    account_id     VARCHAR(20)   NOT NULL,
    currency       VARCHAR(3)    NOT NULL,
    bank_balance   NUMBER(18,2)  NOT NULL,
    statement_date DATE          NOT NULL
);

-- Target table. account_id + currency + statement_date is the
-- natural key: re-running the same file updates existing rows
-- instead of duplicating them. bank_balance may be negative: the
-- account is overdrawn at the bank.
CREATE TABLE IF NOT EXISTS BANK_BALANCES (
    account_id     VARCHAR(20)   NOT NULL,
    currency       VARCHAR(3)    NOT NULL,
    bank_balance   NUMBER(18,2)  NOT NULL,
    statement_date DATE          NOT NULL,
    loaded_at      TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_bank_balances
        PRIMARY KEY (account_id, currency, statement_date)
);

-- The same MERGE the Python loader runs for bank balances. Useful to
-- re-run by hand if a load was staged but not merged.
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
    (s.account_id, s.currency, s.bank_balance, s.statement_date);

-- Cash reconciliation for the latest statement date: booked cash vs
-- bank cash per account and currency. MATCHED means the two agree
-- within a cent of rounding. BREAK is a real difference to chase —
-- an unbooked bank fee, a settlement that hit the bank but was
-- never loaded, or a balance booked to the wrong account.
-- MISSING_BANK_STATEMENT means cash is booked but the bank reported
-- no balance for that account and currency; MISSING_BOOKED means
-- the bank holds cash the warehouse has never booked. Both are
-- breaks: neither side is assumed to be zero.
CREATE OR REPLACE VIEW CASH_RECONCILIATION AS
WITH latest AS (
    SELECT MAX(statement_date) AS statement_date FROM BANK_BALANCES
),
bank AS (
    SELECT b.account_id, b.currency, b.bank_balance, b.statement_date
    FROM BANK_BALANCES b
    JOIN latest l ON b.statement_date = l.statement_date
),
booked AS (
    SELECT c.account_id, c.currency, c.cash_balance, c.as_of_date
    FROM CASH_BALANCES c
    JOIN latest l ON c.as_of_date = l.statement_date
)
SELECT
    COALESCE(bk.account_id, bn.account_id) AS account_id,
    COALESCE(bk.currency, bn.currency)     AS currency,
    COALESCE(bk.as_of_date, bn.statement_date) AS as_of_date,
    bk.cash_balance AS booked_balance,
    bn.bank_balance AS bank_balance,
    bn.bank_balance - bk.cash_balance AS difference,
    CASE
        WHEN bk.account_id IS NULL THEN 'MISSING_BOOKED'
        WHEN bn.account_id IS NULL THEN 'MISSING_BANK_STATEMENT'
        WHEN ABS(bn.bank_balance - bk.cash_balance) <= 0.01 THEN 'MATCHED'
        ELSE 'BREAK'
    END AS status
FROM booked bk
FULL OUTER JOIN bank bn
    ON bn.account_id = bk.account_id
    AND bn.currency = bk.currency;

-- One row per reconciliation status, so the morning check is a
-- glance: how many accounts matched, how many broke, and how much
-- cash is in dispute. total_difference sums the signed difference
-- on BREAK rows only; a missing side has no difference to sum.
CREATE OR REPLACE VIEW CASH_RECONCILIATION_SUMMARY AS
SELECT
    status,
    COUNT(*) AS account_count,
    SUM(CASE WHEN status = 'BREAK' THEN difference ELSE 0 END)
        AS total_difference
FROM CASH_RECONCILIATION
GROUP BY status;
