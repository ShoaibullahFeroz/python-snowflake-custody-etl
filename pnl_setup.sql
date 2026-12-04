-- Snowflake daily P&L for the custodian warehouse.
-- Run in Snowsight or with snowsql after snowflake_setup.sql,
-- prices_setup.sql and nav_setup.sql.
--
-- Daily P&L per account and as-of date has two parts:
--   * unrealized P&L — the gain or loss on holdings still held,
--     from POSITION_VALUATION (market value minus cost basis);
--   * realized P&L — the gain or loss locked in by SELL trades
--     that day, measured against the position's cost basis on or
--     before the trade date.
-- A sell with no position on or before its trade date is flagged
-- NO_COST_BASIS and left out of realized P&L rather than valued
-- at zero — a missing cost basis is a break to chase, not a profit.
-- Realized P&L only appears on dates the account has a position
-- valuation; sells on other dates are still listed in REALIZED_PNL.

USE WAREHOUSE CUSTODY_WH;
USE DATABASE CUSTODY_DB;
USE SCHEMA CUSTODY;

-- Realized P&L per SELL trade: sale proceeds vs the cost basis of
-- the position held on or before the trade date. BUY trades open
-- or add to a position, so they realize nothing.
CREATE OR REPLACE VIEW REALIZED_PNL AS
WITH LATEST_COST AS (
    SELECT
        t.trade_id,
        p.cost_basis
    FROM TRADES t
    JOIN POSITIONS p
        ON p.account_id = t.account_id
        AND p.cusip = t.cusip
    WHERE t.side = 'SELL'
      AND p.as_of_date = (
          SELECT MAX(as_of_date)
          FROM POSITIONS
          WHERE account_id = t.account_id
            AND cusip = t.cusip
            AND as_of_date <= t.trade_date
      )
)
SELECT
    t.trade_id,
    t.account_id,
    t.cusip,
    t.trade_date,
    t.quantity,
    t.price,
    t.quantity * t.price AS proceeds,
    c.cost_basis,
    CASE
        WHEN c.cost_basis IS NULL THEN NULL
        ELSE t.quantity * (t.price - c.cost_basis)
    END AS realized_gain_loss,
    CASE
        WHEN c.cost_basis IS NULL THEN 'NO_COST_BASIS'
        ELSE 'VALUED'
    END AS cost_status
FROM TRADES t
LEFT JOIN LATEST_COST c
    ON c.trade_id = t.trade_id
WHERE t.side = 'SELL';

-- Daily P&L per account and as-of date: unrealized P&L on holdings
-- still held, plus realized P&L from sells that day, plus the
-- change vs the previous day's total so the desk sees the day's
-- move. One row per account and as-of date.
CREATE OR REPLACE VIEW DAILY_PNL AS
WITH DAILY AS (
    SELECT
        v.account_id,
        v.as_of_date,
        SUM(v.unrealized_gain_loss) AS unrealized_gain_loss,
        COALESCE(r.realized_gain_loss, 0) AS realized_gain_loss
    FROM POSITION_VALUATION v
    LEFT JOIN (
        SELECT
            account_id,
            trade_date,
            SUM(realized_gain_loss) AS realized_gain_loss
        FROM REALIZED_PNL
        GROUP BY account_id, trade_date
    ) r
        ON r.account_id = v.account_id
        AND r.trade_date = v.as_of_date
    GROUP BY v.account_id, v.as_of_date, r.realized_gain_loss
)
SELECT
    account_id,
    as_of_date,
    unrealized_gain_loss,
    realized_gain_loss,
    unrealized_gain_loss + realized_gain_loss AS total_pnl,
    LAG(unrealized_gain_loss + realized_gain_loss) OVER (
        PARTITION BY account_id
        ORDER BY as_of_date
    ) AS prev_day_total_pnl,
    (unrealized_gain_loss + realized_gain_loss)
        - LAG(unrealized_gain_loss + realized_gain_loss) OVER (
            PARTITION BY account_id
            ORDER BY as_of_date
        ) AS day_change
FROM DAILY;
