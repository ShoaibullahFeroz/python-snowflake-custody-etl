-- Snowflake pledged holdings setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql and
-- prices_setup.sql. The Python loader (pledged_holdings.py) uses
-- the same tables and MERGE.
--
-- A booked position is not all free to sell or deliver: part of it
-- may be pledged as margin collateral, delivered under a repo, out
-- on securities loan, or segregated as client assets. FREE_HOLDINGS
-- splits each holding into pledged and free quantity so a delivery
-- is never promised against shares the custodian cannot move.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every run,
-- so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE PLEDGED_HOLDINGS_STAGING (
    account_id       VARCHAR(20)  NOT NULL,
    cusip            VARCHAR(9)   NOT NULL,
    pledged_quantity NUMBER(18,6) NOT NULL,
    pledge_reason    VARCHAR(20)  NOT NULL,
    counterparty     VARCHAR(60)  NOT NULL,
    as_of_date       DATE         NOT NULL
);

-- Target table. account_id + cusip + pledge_reason + counterparty +
-- as_of_date is the natural key: the same holding can be pledged to
-- two counterparties for two reasons on the same day, and re-running
-- the same file updates existing rows instead of duplicating them.
CREATE TABLE IF NOT EXISTS PLEDGED_HOLDINGS (
    account_id       VARCHAR(20)  NOT NULL,
    cusip            VARCHAR(9)   NOT NULL,
    pledged_quantity NUMBER(18,6) NOT NULL,
    pledge_reason    VARCHAR(20)  NOT NULL,
    counterparty     VARCHAR(60)  NOT NULL,
    as_of_date       DATE         NOT NULL,
    loaded_at        TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT pk_pledged_holdings
        PRIMARY KEY (account_id, cusip, pledge_reason, counterparty, as_of_date)
);

-- The same MERGE the Python loader runs for pledged holdings. Useful
-- to re-run by hand if a load was staged but not merged.
MERGE INTO PLEDGED_HOLDINGS t USING PLEDGED_HOLDINGS_STAGING s
    ON t.account_id = s.account_id
    AND t.cusip = s.cusip
    AND t.pledge_reason = s.pledge_reason
    AND t.counterparty = s.counterparty
    AND t.as_of_date = s.as_of_date
WHEN MATCHED THEN UPDATE SET
    t.pledged_quantity = s.pledged_quantity,
    t.loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT
    (account_id, cusip, pledged_quantity, pledge_reason,
     counterparty, as_of_date)
VALUES
    (s.account_id, s.cusip, s.pledged_quantity, s.pledge_reason,
     s.counterparty, s.as_of_date);

-- Free vs pledged quantity per holding and as-of date. Pledges for
-- the same holding are summed across reasons and counterparties
-- before comparing with the booked position. FREE means nothing is
-- pledged, PARTIALLY_PLEDGED and FULLY_PLEDGED split the holding,
-- OVER_PLEDGED means more is pledged than the account holds — a
-- break to clear before any delivery is promised — and NO_POSITION
-- means a pledge was loaded for a holding with no booked position
-- that day, which is never assumed to be covered.
CREATE OR REPLACE VIEW FREE_HOLDINGS AS
WITH pledged AS (
    SELECT
        account_id,
        cusip,
        as_of_date,
        SUM(pledged_quantity) AS pledged_quantity,
        COUNT(*) AS pledge_count
    FROM PLEDGED_HOLDINGS
    GROUP BY account_id, cusip, as_of_date
)
SELECT
    COALESCE(p.account_id, pl.account_id) AS account_id,
    COALESCE(p.cusip, pl.cusip)           AS cusip,
    COALESCE(p.as_of_date, pl.as_of_date) AS as_of_date,
    p.quantity AS booked_quantity,
    COALESCE(pl.pledged_quantity, 0) AS pledged_quantity,
    p.quantity - COALESCE(pl.pledged_quantity, 0) AS free_quantity,
    COALESCE(pl.pledge_count, 0) AS pledge_count,
    CASE
        WHEN p.account_id IS NULL THEN 'NO_POSITION'
        WHEN COALESCE(pl.pledged_quantity, 0) > p.quantity
            THEN 'OVER_PLEDGED'
        WHEN COALESCE(pl.pledged_quantity, 0) = p.quantity
            AND p.quantity > 0 THEN 'FULLY_PLEDGED'
        WHEN COALESCE(pl.pledged_quantity, 0) > 0
            THEN 'PARTIALLY_PLEDGED'
        ELSE 'FREE'
    END AS status
FROM POSITIONS p
FULL OUTER JOIN pledged pl
    ON pl.account_id = p.account_id
    AND pl.cusip = p.cusip
    AND pl.as_of_date = p.as_of_date;

-- Pledged value per account and as-of date: each pledge valued at
-- the latest close on or before its as-of date, so the desk can see
-- how much collateral value is tied up and with whom. A pledge with
-- no price is counted in unpriced_pledges and left out of the value
-- rather than valued at zero.
CREATE OR REPLACE VIEW PLEDGED_VALUE AS
SELECT
    pl.account_id,
    pl.as_of_date,
    pl.pledge_reason,
    pl.counterparty,
    SUM(pl.pledged_quantity * pr.close_price) AS pledged_value,
    SUM(CASE WHEN pr.close_price IS NULL THEN 1 ELSE 0 END)
        AS unpriced_pledges
FROM PLEDGED_HOLDINGS pl
LEFT JOIN PRICES pr
    ON pr.cusip = pl.cusip
    AND pr.price_date = (
        SELECT MAX(price_date)
        FROM PRICES
        WHERE cusip = pl.cusip
          AND price_date <= pl.as_of_date
    )
GROUP BY pl.account_id, pl.as_of_date, pl.pledge_reason, pl.counterparty;
