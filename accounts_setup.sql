-- Snowflake account master setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql,
-- cash_balances_setup.sql, cash_recon_setup.sql and
-- pledged_holdings_setup.sql. The Python loader (accounts.py)
-- uses the same tables and MERGE.
--
-- Every trade, position, cash balance and pledge carries an
-- account_id, but nothing said whose account it is or whether it
-- is still open. ACCOUNTS is that master file: one row per
-- account, with its type, base currency and status.
-- UNMAPPED_ACCOUNTS lists account_ids used in the warehouse with
-- no master row, and ACCOUNT_ACTIVITY flags a closed or
-- restricted account that still holds positions or cash, or
-- traded after it stopped being open for business.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every
-- run, so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE ACCOUNTS_STAGING (
    account_id    VARCHAR(20)  NOT NULL,
    account_name  VARCHAR(200) NOT NULL,
    account_type  VARCHAR(20)  NOT NULL,
    base_currency VARCHAR(3)   NOT NULL,
    status        VARCHAR(20)  NOT NULL,
    opened_date   DATE         NOT NULL
);

-- Target table. account_id is the natural key: re-running the
-- same file updates existing rows instead of duplicating them.
-- status is OPEN, RESTRICTED (holdings may stay, no new trades)
-- or CLOSED (nothing should be left in the account at all).
CREATE TABLE IF NOT EXISTS ACCOUNTS (
    account_id    VARCHAR(20)  NOT NULL,
    account_name  VARCHAR(200) NOT NULL,
    account_type  VARCHAR(20)  NOT NULL,
    base_currency VARCHAR(3)   NOT NULL,
    status        VARCHAR(20)  NOT NULL,
    opened_date   DATE         NOT NULL,
    loaded_at     TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_accounts PRIMARY KEY (account_id)
);

-- The same MERGE the Python loader runs for accounts. Useful to
-- re-run by hand if a load was staged but not merged.
MERGE INTO ACCOUNTS t USING ACCOUNTS_STAGING s
    ON t.account_id = s.account_id
WHEN MATCHED THEN UPDATE SET
    t.account_name = s.account_name,
    t.account_type = s.account_type,
    t.base_currency = s.base_currency,
    t.status = s.status,
    t.opened_date = s.opened_date,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (account_id, account_name, account_type,
     base_currency, status, opened_date)
VALUES
    (s.account_id, s.account_name, s.account_type,
     s.base_currency, s.status, s.opened_date);

-- Account ids used anywhere in the warehouse with no master row:
-- a typo'd account_id on a trade, or a new account whose master
-- file was never loaded. Either way the holdings cannot be
-- reported to a client until the master row exists, so this is
-- checked before the NAV is struck, the same way UNMAPPED_CUSIPS
-- is checked for securities.
CREATE OR REPLACE VIEW UNMAPPED_ACCOUNTS AS
WITH used AS (
    SELECT account_id, 'TRADES' AS source_table FROM TRADES
    UNION ALL
    SELECT account_id, 'POSITIONS' FROM POSITIONS
    UNION ALL
    SELECT account_id, 'CASH_BALANCES' FROM CASH_BALANCES
    UNION ALL
    SELECT account_id, 'BANK_BALANCES' FROM BANK_BALANCES
    UNION ALL
    SELECT account_id, 'PLEDGED_HOLDINGS' FROM PLEDGED_HOLDINGS
)
SELECT
    u.account_id,
    u.source_table,
    COUNT(*) AS row_count
FROM used u
LEFT JOIN ACCOUNTS a
    ON a.account_id = u.account_id
WHERE a.account_id IS NULL
GROUP BY u.account_id, u.source_table;

-- One row per master account with its latest activity. A CLOSED
-- account that still holds a position or a cash balance, or a
-- RESTRICTED account with a trade in the last 7 days, is flagged
-- rather than left to look like a normal account: assets left in
-- a closed account belong to somebody, and new trades in a
-- restricted account need compliance to clear them. An OPEN
-- account with no position, cash or trade at all is flagged
-- NO_ACTIVITY so a master row loaded by mistake is visible.
CREATE OR REPLACE VIEW ACCOUNT_ACTIVITY AS
SELECT
    a.account_id,
    a.account_name,
    a.account_type,
    a.base_currency,
    a.status,
    a.opened_date,
    (SELECT MAX(t.trade_date) FROM TRADES t
      WHERE t.account_id = a.account_id) AS last_trade_date,
    (SELECT MAX(p.as_of_date) FROM POSITIONS p
      WHERE p.account_id = a.account_id) AS last_position_date,
    (SELECT COUNT(*) FROM POSITIONS p
      WHERE p.account_id = a.account_id
        AND p.as_of_date = (
            SELECT MAX(as_of_date) FROM POSITIONS
            WHERE account_id = a.account_id
        )
        AND p.quantity <> 0) AS open_holdings,
    (SELECT MAX(c.as_of_date) FROM CASH_BALANCES c
      WHERE c.account_id = a.account_id) AS last_cash_date,
    CASE
        WHEN a.status = 'CLOSED' AND (
            EXISTS (SELECT 1 FROM POSITIONS p
                     WHERE p.account_id = a.account_id
                       AND p.quantity <> 0
                       AND p.as_of_date = (
                           SELECT MAX(as_of_date) FROM POSITIONS
                           WHERE account_id = a.account_id))
            OR EXISTS (SELECT 1 FROM CASH_BALANCES c
                        WHERE c.account_id = a.account_id
                          AND c.cash_balance <> 0
                          AND c.as_of_date = (
                              SELECT MAX(as_of_date)
                              FROM CASH_BALANCES
                              WHERE account_id = a.account_id))
        ) THEN 'CLOSED_WITH_ASSETS'
        WHEN a.status = 'RESTRICTED' AND EXISTS (
            SELECT 1 FROM TRADES t
            WHERE t.account_id = a.account_id
              AND t.trade_date >= DATEADD(day, -7, CURRENT_DATE())
        ) THEN 'RESTRICTED_BUT_TRADING'
        WHEN a.status = 'OPEN'
             AND NOT EXISTS (SELECT 1 FROM TRADES t
                              WHERE t.account_id = a.account_id)
             AND NOT EXISTS (SELECT 1 FROM POSITIONS p
                              WHERE p.account_id = a.account_id)
             AND NOT EXISTS (SELECT 1 FROM CASH_BALANCES c
                              WHERE c.account_id = a.account_id)
            THEN 'NO_ACTIVITY'
        ELSE 'OK'
    END AS activity_status
FROM ACCOUNTS a;
