-- Securities master setup for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql.
-- The SECURITIES target table is created in snowflake_setup.sql;
-- this file adds the staging table, the MERGE, and a view that
-- lists CUSIPs used in the warehouse with no security master row.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Raw landing table. The ETL truncates and reloads this on every run,
-- so it always holds exactly the last file that was loaded.
CREATE OR REPLACE TABLE SECURITIES_STAGING (
    cusip         VARCHAR(9)   NOT NULL,
    isin          VARCHAR(12),
    ticker        VARCHAR(20)  NOT NULL,
    security_name VARCHAR(200) NOT NULL,
    asset_class   VARCHAR(40)  NOT NULL,
    currency      VARCHAR(3)   NOT NULL
);

-- The MERGE for securities. Useful to re-run by hand if a load was
-- staged but not merged. cusip is the natural key: re-running the
-- same file updates existing rows instead of duplicating them.
MERGE INTO SECURITIES t USING SECURITIES_STAGING s
    ON t.cusip = s.cusip
WHEN MATCHED THEN UPDATE SET
    t.isin = s.isin,
    t.ticker = s.ticker,
    t.security_name = s.security_name,
    t.asset_class = s.asset_class,
    t.currency = s.currency
WHEN NOT MATCHED THEN INSERT
    (cusip, isin, ticker, security_name, asset_class, currency)
VALUES
    (s.cusip, s.isin, s.ticker, s.security_name, s.asset_class,
     s.currency);

-- CUSIPs that appear in trades, positions, prices or corporate
-- actions but have no row in SECURITIES. Every CUSIP in the
-- warehouse must have a security master row: the data quality
-- checks flag trades and positions in unknown CUSIPs, and a
-- holding with no security master row cannot be classified by
-- asset class or currency for reporting. A row here means the
-- security master file is behind the daily feeds and must be
-- reloaded before the NAV is struck.
CREATE OR REPLACE VIEW UNMAPPED_CUSIPS AS
SELECT cusip, 'TRADES' AS source_table, COUNT(*) AS row_count
FROM TRADES
WHERE cusip NOT IN (SELECT cusip FROM SECURITIES)
GROUP BY cusip
UNION ALL
SELECT cusip, 'POSITIONS' AS source_table, COUNT(*) AS row_count
FROM POSITIONS
WHERE cusip NOT IN (SELECT cusip FROM SECURITIES)
GROUP BY cusip
UNION ALL
SELECT cusip, 'PRICES' AS source_table, COUNT(*) AS row_count
FROM PRICES
WHERE cusip NOT IN (SELECT cusip FROM SECURITIES)
GROUP BY cusip
UNION ALL
SELECT cusip, 'CORPORATE_ACTIONS' AS source_table, COUNT(*) AS row_count
FROM CORPORATE_ACTIONS
WHERE cusip NOT IN (SELECT cusip FROM SECURITIES)
GROUP BY cusip;
