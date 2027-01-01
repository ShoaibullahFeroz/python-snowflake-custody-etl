-- Snowflake depository holdings setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql and
-- prices_setup.sql. The Python loader (depository_holdings.py)
-- uses the same tables and MERGE.
--
-- A booked position says how much an account holds; it does not say
-- where the securities are. The same holding can be split across
-- depositories -- DTC, Fedwire, Euroclear, Clearstream -- and a
-- delivery can only be made from the depository where the shares
-- actually sit. DEPOSITORY_RECONCILIATION checks that the
-- depository quantities add back to the booked position for the
-- same date: shares booked but held nowhere, or held at a
-- depository but never booked, are a BREAK to clear before a
-- settlement is promised against them.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every
-- run, so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE DEPOSITORY_HOLDINGS_STAGING (
    account_id VARCHAR(20)  NOT NULL,
    cusip      VARCHAR(9)   NOT NULL,
    depository VARCHAR(20)  NOT NULL,
    quantity   NUMBER(18,6) NOT NULL,
    as_of_date DATE         NOT NULL
);

-- Target table. account + CUSIP + depository + as-of date is the
-- natural key, so one holding split across two depositories on the
-- same day is two rows, and re-running the same file updates rows
-- instead of duplicating them.
CREATE TABLE IF NOT EXISTS DEPOSITORY_HOLDINGS (
    account_id VARCHAR(20)  NOT NULL,
    cusip      VARCHAR(9)   NOT NULL,
    depository VARCHAR(20)  NOT NULL,
    quantity   NUMBER(18,6) NOT NULL,
    as_of_date DATE         NOT NULL,
    loaded_at  TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_depository_holdings
        PRIMARY KEY (account_id, cusip, depository, as_of_date)
);

-- The same MERGE the Python loader runs for depository holdings.
-- Useful to re-run by hand if a load was staged but not merged.
MERGE INTO DEPOSITORY_HOLDINGS t
USING DEPOSITORY_HOLDINGS_STAGING s
    ON t.account_id = s.account_id
    AND t.cusip = s.cusip
    AND t.depository = s.depository
    AND t.as_of_date = s.as_of_date
WHEN MATCHED THEN UPDATE SET
    t.quantity = s.quantity,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (account_id, cusip, depository, quantity, as_of_date)
VALUES
    (s.account_id, s.cusip, s.depository, s.quantity, s.as_of_date);

-- Do the depositories add back to the book? For every account,
-- CUSIP and date that appears on either side, compare the booked
-- POSITIONS quantity with the sum held across depositories.
-- MATCHED when they agree, BREAK when both sides exist but differ
-- -- a delivery that left the depository but was never booked, or
-- a booking with no shares behind it -- MISSING_DEPOSITORY when a
-- position is booked but no depository reports holding it, and
-- NO_BOOKED_POSITION when a depository holds shares the warehouse
-- never booked. Neither side is assumed to be zero.
CREATE OR REPLACE VIEW DEPOSITORY_RECONCILIATION AS
WITH booked AS (
    SELECT account_id, cusip, as_of_date, quantity AS booked_quantity
    FROM POSITIONS
),
held AS (
    SELECT
        account_id,
        cusip,
        as_of_date,
        SUM(quantity) AS depository_quantity,
        COUNT(*) AS depository_count
    FROM DEPOSITORY_HOLDINGS
    GROUP BY account_id, cusip, as_of_date
)
SELECT
    COALESCE(b.account_id, h.account_id) AS account_id,
    COALESCE(b.cusip, h.cusip) AS cusip,
    COALESCE(b.as_of_date, h.as_of_date) AS as_of_date,
    b.booked_quantity,
    h.depository_quantity,
    h.depository_count,
    h.depository_quantity - b.booked_quantity AS difference,
    CASE
        WHEN b.booked_quantity IS NULL THEN 'NO_BOOKED_POSITION'
        WHEN h.depository_quantity IS NULL THEN 'MISSING_DEPOSITORY'
        WHEN h.depository_quantity = b.booked_quantity THEN 'MATCHED'
        ELSE 'BREAK'
    END AS status
FROM booked b
FULL OUTER JOIN held h
    ON h.account_id = b.account_id
    AND h.cusip = b.cusip
    AND h.as_of_date = b.as_of_date;

-- What sits where, valued: each depository holding at the latest
-- close on or before its as-of date, so the desk can see how much
-- value is tied up at each depository per account. Holdings with
-- no price are counted in unpriced_count and left out of the
-- market value rather than valued at zero.
CREATE OR REPLACE VIEW HOLDINGS_BY_DEPOSITORY AS
SELECT
    d.account_id,
    d.depository,
    d.as_of_date,
    COUNT(*) AS holding_count,
    SUM(CASE WHEN p.close_price IS NULL THEN 1 ELSE 0 END)
        AS unpriced_count,
    SUM(d.quantity * p.close_price) AS market_value
FROM DEPOSITORY_HOLDINGS d
LEFT JOIN PRICES p
    ON p.cusip = d.cusip
    AND p.price_date = (
        SELECT MAX(p2.price_date)
        FROM PRICES p2
        WHERE p2.cusip = d.cusip
          AND p2.price_date <= d.as_of_date
    )
GROUP BY d.account_id, d.depository, d.as_of_date;
