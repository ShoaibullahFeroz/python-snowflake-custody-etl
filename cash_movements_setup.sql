-- Snowflake cash movements setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql and
-- cash_balances_setup.sql. The Python loader (cash_movements.py)
-- uses the same tables and MERGE.
--
-- A cash balance only says where an account ended up; the
-- movements behind it say why it moved. Amounts are always
-- positive and the direction comes from movement_type, so the
-- views sign each movement before adding it up.
-- CASH_MOVEMENT_RECONCILIATION checks that the net signed
-- movements between two balance snapshots explain the change in
-- CASH_BALANCES: a balance that moved for no booked reason is a
-- BREAK, and the first snapshot is flagged FIRST_SNAPSHOT rather
-- than assumed to start from zero.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every
-- run, so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE CASH_MOVEMENTS_STAGING (
    movement_id   VARCHAR(20)  NOT NULL,
    account_id    VARCHAR(20)  NOT NULL,
    currency      VARCHAR(3)   NOT NULL,
    movement_type VARCHAR(20)  NOT NULL,
    amount        NUMBER(18,2) NOT NULL,
    value_date    DATE         NOT NULL,
    reference     VARCHAR(60)  NOT NULL
);

-- Target table. movement_id is the natural key: re-running the
-- same file updates rows instead of duplicating them. amount is
-- always positive; DEPOSIT, SETTLEMENT_SELL, DIVIDEND, COUPON and
-- INTEREST add cash, WITHDRAWAL, SETTLEMENT_BUY, FEE and TAX draw
-- it down. reference points back at the source -- a trade_id for
-- a settlement, an action_id for income, a wire reference for a
-- deposit.
CREATE TABLE IF NOT EXISTS CASH_MOVEMENTS (
    movement_id   VARCHAR(20)  NOT NULL,
    account_id    VARCHAR(20)  NOT NULL,
    currency      VARCHAR(3)   NOT NULL,
    movement_type VARCHAR(20)  NOT NULL,
    amount        NUMBER(18,2) NOT NULL,
    value_date    DATE         NOT NULL,
    reference     VARCHAR(60)  NOT NULL,
    loaded_at     TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_cash_movements PRIMARY KEY (movement_id)
);

-- The same MERGE the Python loader runs for cash movements.
-- Useful to re-run by hand if a load was staged but not merged.
MERGE INTO CASH_MOVEMENTS t
USING CASH_MOVEMENTS_STAGING s
    ON t.movement_id = s.movement_id
WHEN MATCHED THEN UPDATE SET
    t.account_id = s.account_id,
    t.currency = s.currency,
    t.movement_type = s.movement_type,
    t.amount = s.amount,
    t.value_date = s.value_date,
    t.reference = s.reference,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (movement_id, account_id, currency, movement_type,
     amount, value_date, reference)
VALUES
    (s.movement_id, s.account_id, s.currency, s.movement_type,
     s.amount, s.value_date, s.reference);

-- Daily cash in, cash out and net movement per account and
-- currency. This is the day's cash story in one row: how much
-- settled in, how much settled out, and what the balance should
-- have done because of it.
CREATE OR REPLACE VIEW DAILY_CASH_MOVEMENTS AS
SELECT
    account_id,
    currency,
    value_date,
    COUNT(*) AS movement_count,
    SUM(CASE WHEN movement_type IN ('DEPOSIT', 'SETTLEMENT_SELL',
                                    'DIVIDEND', 'COUPON', 'INTEREST')
             THEN amount ELSE 0 END) AS cash_in,
    SUM(CASE WHEN movement_type IN ('WITHDRAWAL', 'SETTLEMENT_BUY',
                                    'FEE', 'TAX')
             THEN amount ELSE 0 END) AS cash_out,
    SUM(CASE WHEN movement_type IN ('DEPOSIT', 'SETTLEMENT_SELL',
                                    'DIVIDEND', 'COUPON', 'INTEREST')
             THEN amount ELSE -amount END) AS net_movement
FROM CASH_MOVEMENTS
GROUP BY account_id, currency, value_date;

-- Does the ledger explain the balance? For each cash balance
-- snapshot, compare the change since the previous snapshot with
-- the net signed movements valued after the previous snapshot
-- date and on or before this one. MATCHED within a cent, BREAK
-- for a real difference -- a movement booked twice, a fee taken
-- but never loaded, a settlement valued on the wrong day. The
-- first snapshot has nothing to compare against, so it is
-- flagged FIRST_SNAPSHOT instead of being reconciled from zero.
CREATE OR REPLACE VIEW CASH_MOVEMENT_RECONCILIATION AS
WITH snapshots AS (
    SELECT
        account_id,
        currency,
        cash_balance,
        as_of_date,
        LAG(cash_balance) OVER (
            PARTITION BY account_id, currency
            ORDER BY as_of_date
        ) AS previous_balance,
        LAG(as_of_date) OVER (
            PARTITION BY account_id, currency
            ORDER BY as_of_date
        ) AS previous_date
    FROM CASH_BALANCES
)
SELECT
    s.account_id,
    s.currency,
    s.as_of_date,
    s.previous_date,
    s.previous_balance,
    s.cash_balance,
    s.cash_balance - s.previous_balance AS balance_change,
    COALESCE(SUM(
        CASE WHEN m.movement_type IN ('DEPOSIT', 'SETTLEMENT_SELL',
                                      'DIVIDEND', 'COUPON', 'INTEREST')
             THEN m.amount ELSE -m.amount END
    ), 0) AS net_movements,
    (s.cash_balance - s.previous_balance) - COALESCE(SUM(
        CASE WHEN m.movement_type IN ('DEPOSIT', 'SETTLEMENT_SELL',
                                      'DIVIDEND', 'COUPON', 'INTEREST')
             THEN m.amount ELSE -m.amount END
    ), 0) AS difference,
    CASE
        WHEN s.previous_date IS NULL THEN 'FIRST_SNAPSHOT'
        WHEN ABS((s.cash_balance - s.previous_balance) - COALESCE(SUM(
            CASE WHEN m.movement_type IN ('DEPOSIT', 'SETTLEMENT_SELL',
                                          'DIVIDEND', 'COUPON', 'INTEREST')
                 THEN m.amount ELSE -m.amount END
        ), 0)) <= 0.01 THEN 'MATCHED'
        ELSE 'BREAK'
    END AS status
FROM snapshots s
LEFT JOIN CASH_MOVEMENTS m
    ON m.account_id = s.account_id
    AND m.currency = s.currency
    AND m.value_date > s.previous_date
    AND m.value_date <= s.as_of_date
GROUP BY s.account_id, s.currency, s.as_of_date, s.previous_date,
         s.previous_balance, s.cash_balance;
