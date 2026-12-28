-- Snowflake standing settlement instructions (SSI) setup for the
-- custodian warehouse. Run in Snowsight or with snowsql after
-- snowflake_setup.sql. The Python loader
-- (settlement_instructions.py) uses the same tables and MERGE.
--
-- A booked trade still fails if the custodian has no instruction
-- telling the depository which account to settle into.
-- ACTIVE_SETTLEMENT_INSTRUCTIONS is the instruction in force today
-- per account, depository and currency, and ACCOUNTS_WITHOUT_SSI
-- lists accounts that have traded with no active instruction at
-- all, so the gap is closed before the next settlement date.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every
-- run, so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE SETTLEMENT_INSTRUCTIONS_STAGING (
    account_id         VARCHAR(20) NOT NULL,
    depository         VARCHAR(20) NOT NULL,
    settlement_account VARCHAR(60) NOT NULL,
    currency           VARCHAR(3)  NOT NULL,
    status             VARCHAR(10) NOT NULL,
    effective_date     DATE        NOT NULL
);

-- Target table. account_id + depository + currency + effective_date
-- is the natural key: a changed instruction is a new row from its
-- effective date, the old row stays for audit, and re-running the
-- same file updates rows instead of duplicating them.
CREATE TABLE IF NOT EXISTS SETTLEMENT_INSTRUCTIONS (
    account_id         VARCHAR(20) NOT NULL,
    depository         VARCHAR(20) NOT NULL,
    settlement_account VARCHAR(60) NOT NULL,
    currency           VARCHAR(3)  NOT NULL,
    status             VARCHAR(10) NOT NULL,
    effective_date     DATE        NOT NULL,
    loaded_at          TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_settlement_instructions
        PRIMARY KEY (account_id, depository, currency, effective_date)
);

-- The same MERGE the Python loader runs for settlement
-- instructions. Useful to re-run by hand if a load was staged but
-- not merged.
MERGE INTO SETTLEMENT_INSTRUCTIONS t
USING SETTLEMENT_INSTRUCTIONS_STAGING s
    ON t.account_id = s.account_id
    AND t.depository = s.depository
    AND t.currency = s.currency
    AND t.effective_date = s.effective_date
WHEN MATCHED THEN UPDATE SET
    t.settlement_account = s.settlement_account,
    t.status = s.status,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (account_id, depository, settlement_account,
     currency, status, effective_date)
VALUES
    (s.account_id, s.depository, s.settlement_account,
     s.currency, s.status, s.effective_date);

-- The instruction in force today: the latest effective_date on or
-- before today per account, depository and currency, kept only
-- when that latest row is ACTIVE. An account whose newest
-- instruction was switched INACTIVE has no instruction in force,
-- even though older ACTIVE rows exist -- settling against a
-- withdrawn instruction is how deliveries go to a closed account.
CREATE OR REPLACE VIEW ACTIVE_SETTLEMENT_INSTRUCTIONS AS
SELECT
    account_id,
    depository,
    settlement_account,
    currency,
    effective_date
FROM SETTLEMENT_INSTRUCTIONS
WHERE effective_date <= CURRENT_DATE()
QUALIFY ROW_NUMBER() OVER (
    PARTITION BY account_id, depository, currency
    ORDER BY effective_date DESC
) = 1
AND status = 'ACTIVE';

-- Accounts that have traded but have no active instruction in
-- force. Their next trade has nowhere to settle, so each row here
-- is an SSI to chase with the client or counterparty before the
-- settlement date, not after the fail. latest_settlement_date
-- shows how soon the exposure lands.
CREATE OR REPLACE VIEW ACCOUNTS_WITHOUT_SSI AS
SELECT
    t.account_id,
    COUNT(*) AS trade_count,
    MAX(t.trade_date) AS latest_trade_date,
    MAX(t.settlement_date) AS latest_settlement_date
FROM TRADES t
LEFT JOIN ACTIVE_SETTLEMENT_INSTRUCTIONS ssi
    ON ssi.account_id = t.account_id
WHERE ssi.account_id IS NULL
GROUP BY t.account_id;
