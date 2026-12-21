-- Snowflake position movement reporting for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql and
-- corporate_actions_setup.sql.
--
-- POSITION_RECONCILIATION checks the booked quantity against every
-- settled trade ever loaded, so one old break stays on the report
-- forever. POSITION_MOVEMENTS asks the daily question instead: what
-- changed since the previous position snapshot for this account and
-- CUSIP, and do the trades that settled in between explain it?
--
-- A movement no settled trade explains is how a free delivery, a
-- stock loan return, a transfer in or out, or a booking error first
-- shows up. It is flagged UNEXPLAINED rather than netted away, so
-- the custody desk can chase the movement the day it happens
-- instead of finding it in the cumulative break weeks later.
--
-- The first snapshot for an account and CUSIP is flagged
-- FIRST_SNAPSHOT with no unexplained quantity: with no previous
-- snapshot there is nothing to explain the opening quantity
-- against, and assuming the account held zero before the first
-- load would flag every opening position as a break.
--
-- A SPLIT corporate action with an ex date inside the movement
-- window also changes the quantity with no trade behind it, so
-- split_in_window is shown on the row: check CORPORATE_ACTIONS
-- before treating an UNEXPLAINED movement in that window as a
-- booking error.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- One row per account, CUSIP and position snapshot: quantity now,
-- quantity at the previous snapshot, the change, the net quantity
-- from trades that settled after the previous snapshot date and on
-- or before this one, and whatever change is left unexplained.
CREATE OR REPLACE VIEW POSITION_MOVEMENTS AS
WITH snapshots AS (
    SELECT
        account_id,
        cusip,
        quantity,
        as_of_date,
        LAG(quantity) OVER (
            PARTITION BY account_id, cusip
            ORDER BY as_of_date
        ) AS previous_quantity,
        LAG(as_of_date) OVER (
            PARTITION BY account_id, cusip
            ORDER BY as_of_date
        ) AS previous_as_of_date
    FROM POSITIONS
),
settled AS (
    SELECT
        s.account_id,
        s.cusip,
        s.as_of_date,
        COALESCE(SUM(
            CASE WHEN t.side = 'BUY' THEN t.quantity
                 WHEN t.side = 'SELL' THEN -t.quantity
                 ELSE 0 END
        ), 0) AS settled_quantity,
        COUNT(t.trade_id) AS settled_trades
    FROM snapshots s
    LEFT JOIN TRADES t
        ON t.account_id = s.account_id
        AND t.cusip = s.cusip
        AND t.settlement_date > s.previous_as_of_date
        AND t.settlement_date <= s.as_of_date
    GROUP BY s.account_id, s.cusip, s.as_of_date
)
SELECT
    s.account_id,
    s.cusip,
    sec.ticker,
    s.previous_as_of_date,
    s.as_of_date,
    s.previous_quantity,
    s.quantity AS quantity,
    CASE
        WHEN s.previous_quantity IS NULL THEN NULL
        ELSE s.quantity - s.previous_quantity
    END AS quantity_change,
    st.settled_trades,
    st.settled_quantity,
    CASE
        WHEN s.previous_quantity IS NULL THEN NULL
        ELSE (s.quantity - s.previous_quantity) - st.settled_quantity
    END AS unexplained_quantity,
    EXISTS (
        SELECT 1
        FROM CORPORATE_ACTIONS ca
        WHERE ca.cusip = s.cusip
          AND ca.action_type = 'SPLIT'
          AND ca.ex_date > s.previous_as_of_date
          AND ca.ex_date <= s.as_of_date
    ) AS split_in_window,
    CASE
        WHEN s.previous_quantity IS NULL THEN 'FIRST_SNAPSHOT'
        WHEN (s.quantity - s.previous_quantity) - st.settled_quantity = 0
            THEN 'EXPLAINED'
        ELSE 'UNEXPLAINED'
    END AS movement_status
FROM snapshots s
JOIN settled st
    ON st.account_id = s.account_id
    AND st.cusip = s.cusip
    AND st.as_of_date = s.as_of_date
LEFT JOIN SECURITIES sec
    ON sec.cusip = s.cusip;

-- Daily roll-up for the morning report: how many movements were
-- checked, how many no settled trade explains, and how many
-- accounts they touch. A day with unexplained movements is cleared
-- before the NAV is struck, since a quantity nobody can explain
-- values the account on shares it may not hold.
CREATE OR REPLACE VIEW POSITION_MOVEMENT_SUMMARY AS
SELECT
    as_of_date,
    COUNT(*) AS movements_checked,
    SUM(CASE WHEN movement_status = 'EXPLAINED' THEN 1 ELSE 0 END)
        AS explained_movements,
    SUM(CASE WHEN movement_status = 'UNEXPLAINED' THEN 1 ELSE 0 END)
        AS unexplained_movements,
    COUNT(DISTINCT CASE
        WHEN movement_status = 'UNEXPLAINED' THEN account_id
    END) AS accounts_with_unexplained,
    SUM(CASE WHEN movement_status = 'FIRST_SNAPSHOT' THEN 1 ELSE 0 END)
        AS first_snapshots
FROM POSITION_MOVEMENTS
GROUP BY as_of_date;
