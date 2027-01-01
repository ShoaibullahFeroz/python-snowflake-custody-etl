# Python Snowflake Custody ETL

Loads daily trades, positions, close prices, corporate actions,
cash balances, and FX rates, plus securities and account master
files, into a
Snowflake custodian data warehouse: staging with PUT/COPY, then
MERGE upserts into the target tables, plus a
reconciliation view that flags breaks between traded and booked
positions, a daily settlement fails report that ages unsettled
trades and values them, and exposure views that break each account
down by asset class and flag single-name concentration.

## What it loads

- **Trades** — trade_id, account, CUSIP, side (BUY/SELL), quantity,
  price, trade date, settlement date, settlement cycle (T+1 / T+2).
  Natural key is `trade_id`: re-running a file updates rows instead
  of duplicating them.
- **Positions** — account, CUSIP, quantity, cost basis, as-of date.
  Natural key is account + CUSIP + as-of date.
- **Securities** — CUSIP, ISIN, ticker, security name, asset class,
  currency. Natural key is `cusip`: re-running the file updates
  rows instead of duplicating them. The `UNMAPPED_CUSIPS` view in
  `securities_setup.sql` lists CUSIPs used in trades, positions,
  prices or corporate actions that have no row in `SECURITIES` —
  a missing security must be added before the NAV is struck.
- **Prices** — CUSIP, price date, close price. Natural key is
  CUSIP + price date. Used to value holdings for the NAV run; the
  `PRICE_MOVES` view in `prices_setup.sql` shows the daily change
  per CUSIP.
- **Corporate actions** — action_id, CUSIP, type (DIVIDEND, COUPON,
  SPLIT), ex date, record date, pay date, amount per share, currency.
  Natural key is `action_id`. For DIVIDEND / COUPON the amount is
  the cash paid per share; for SPLIT it is the split ratio (new
  shares per old share, e.g. 2.00 for a 2-for-1 split). The
  `INCOME_DUE` view in `corporate_actions_setup.sql` works out the
  cash each account is owed from its latest position on or before
  the record date.
- **Cash balances** — account, currency, cash balance, as-of date.
  Natural key is account + currency + as-of date. A negative
  balance means the account is overdrawn. The `CASH_POSITION`
  view in `cash_balances_setup.sql` shows the latest balance per
  account and currency, flagged `OVERDRAWN` when it is below zero.
- **FX rates** — currency, rate date, USD rate (USD per one unit,
  so EUR at 1.08 means 1 EUR = 1.08 USD). Natural key is currency +
  rate date. Loaded by `fx_rates.py`. The `CASH_IN_USD` view in
  `fx_rates_setup.sql` converts the latest cash balance per account
  and currency to USD at the latest rate on or before its as-of
  date — a EUR balance cannot just be added to a USD one for the
  NAV. A balance with no rate is flagged `MISSING_FX_RATE` and left
  out rather than valued at zero, and `ACCOUNT_CASH_USD` totals the
  converted cash per account with a count of unconverted balances.
- **Settlement fails** — no new load: the `SETTLEMENT_FAILS` view
  in `settlement_fails_setup.sql` reports trades past their
  settlement date, with days past due, an aging bucket
  (1-3 days, 4-7 days, over 7 days), and the fail value
  (quantity * trade price). `SETTLEMENT_FAILS_BY_ACCOUNT` rolls
  fails up per account: count, total value at risk, and oldest
  fail date.
- **NAV** — no new load: the `ACCOUNT_NAV` view in `nav_setup.sql`
  values each holding at the latest close on or before its as-of
  date and adds the latest cash balance, giving the net asset value
  per account and date. `POSITION_VALUATION` shows each holding's
  market value and unrealized gain or loss against cost basis, and
  `LATEST_NAV` is the per-account NAV the custody desk reports
  each morning. A holding with no price is flagged `UNPRICED` and
  left out of the NAV rather than valued at zero.
- **Daily P&L** — no new load: the `REALIZED_PNL` view in
  `pnl_setup.sql` works out the gain or loss on each SELL trade
  against the position's cost basis on or before the trade date,
  and `DAILY_PNL` adds that realized P&L to the unrealized P&L
  from `POSITION_VALUATION` per account and as-of date, with the
  change vs the previous day's total. A sell with no position on
  or before its trade date is flagged `NO_COST_BASIS` and left
  out of realized P&L instead of being valued at zero.

- **Exposure** — no new load: the `ACCOUNT_EXPOSURE` view in
  `exposure_setup.sql` breaks each account's valued holdings down
  by asset class with each class's share of the account, and
  `HOLDING_CONCENTRATION` flags any single CUSIP at 25% or more of
  the account's valued holdings as `CONCENTRATED` (10% or more is
  `WATCH`). Unpriced holdings are counted but left out of the
  percentages, and a holding with no `SECURITIES` row is grouped
  under `UNMAPPED` rather than dropped.
- **Cash forecast** — no new load: the `SETTLEMENT_CASH_FLOWS` view
  in `cash_forecast_setup.sql` lists every upcoming cash movement —
  buy settlements as cash out, sell settlements and dividend / coupon
  income as cash in — and `ACCOUNT_CASH_FORECAST` nets the next
  7 days of flows against the latest cash balance per account and
  currency. A projected balance below zero is flagged `SHORTFALL`
  so the account can be funded before its buys settle, and an
  account with flows due but no cash balance loaded is flagged
  `NO_CASH_BALANCE` instead of being projected from zero.
- **Cash reconciliation** — bank statement balances (account,
  currency, bank balance, statement date), loaded by
  `cash_recon.py`. Natural key is account + currency + statement
  date. The `CASH_RECONCILIATION` view in `cash_recon_setup.sql`
  compares the latest statement against the booked `CASH_BALANCES`
  for the same date: `MATCHED` within a cent, `BREAK` for a real
  difference (an unbooked bank fee, a settlement that hit the bank
  but was never loaded), `MISSING_BANK_STATEMENT` when cash is
  booked but the bank reported no balance, and `MISSING_BOOKED`
  when the bank holds cash the warehouse never booked — neither
  side is assumed to be zero. `CASH_RECONCILIATION_SUMMARY` counts
  accounts per status with the total break difference.
- **Position movements** — no new load: the `POSITION_MOVEMENTS`
  view in `position_movements_setup.sql` compares each position
  snapshot with the previous one for the same account and CUSIP
  and checks the change against the trades that settled in
  between. A change no settled trade explains — a free delivery, a
  transfer, a booking error — is flagged `UNEXPLAINED` the day it
  happens instead of sitting in the cumulative
  `POSITION_RECONCILIATION` break, the first snapshot is flagged
  `FIRST_SNAPSHOT` rather than assumed to start from zero, and a
  `SPLIT` ex date inside the window is shown so a split is not
  chased as an error. `POSITION_MOVEMENT_SUMMARY` counts explained
  and unexplained movements per date.
- **Pledged holdings** — account, CUSIP, pledged quantity, reason
  (MARGIN, REPO, SECURITIES_LENDING, SEGREGATED), counterparty,
  as-of date, loaded by `pledged_holdings.py`. Natural key is
  account + CUSIP + reason + counterparty + as-of date, so one
  holding can be pledged to two counterparties on the same day.
  A booked position is not all free to sell or deliver: the
  `FREE_HOLDINGS` view in `pledged_holdings_setup.sql` splits each
  holding into pledged and free quantity and flags `OVER_PLEDGED`
  when more is pledged than the account holds and `NO_POSITION`
  when a pledge has no booked position behind it. `PLEDGED_VALUE`
  values each pledge at the latest close on or before its as-of
  date, per account, reason and counterparty.
- **Accounts** — account_id, account name, account type (CUSTODY,
  MARGIN, RETIREMENT, TRUST, OMNIBUS), base currency, status
  (OPEN, RESTRICTED, CLOSED), opened date, loaded by
  `accounts.py`. Natural key is `account_id`: re-running the file
  updates rows instead of duplicating them. The
  `UNMAPPED_ACCOUNTS` view in `accounts_setup.sql` lists
  account_ids used in trades, positions, cash balances, bank
  balances or pledged holdings that have no master row — a typo'd
  account_id or a new account whose master file was never loaded.
  `ACCOUNT_ACTIVITY` shows each account's latest trade, position
  and cash date and flags `CLOSED_WITH_ASSETS` (a closed account
  still holding positions or cash), `RESTRICTED_BUT_TRADING` (a
  restricted account with a trade in the last 7 days) and
  `NO_ACTIVITY` (an open account with nothing in it at all).
- **Settlement instructions** — account, depository (DTC, FEDWIRE,
  EUROCLEAR, CLEARSTREAM), settlement account, currency, status
  (ACTIVE, INACTIVE), effective date, loaded by
  `settlement_instructions.py`. Natural key is account + depository
  + currency + effective date, so a changed instruction is a new
  row from its effective date and the old row stays for audit. The
  `ACTIVE_SETTLEMENT_INSTRUCTIONS` view in
  `settlement_instructions_setup.sql` is the instruction in force
  today — the latest row on or before today, kept only when it is
  ACTIVE, so a withdrawn instruction is never settled against —
  and `ACCOUNTS_WITHOUT_SSI` lists accounts that have traded with
  no active instruction in force, whose next trade has nowhere to
  settle.
- **Cash movements** — movement_id, account, currency, type
  (DEPOSIT, WITHDRAWAL, SETTLEMENT_BUY, SETTLEMENT_SELL, DIVIDEND,
  COUPON, FEE, TAX, INTEREST), amount, value date, reference,
  loaded by `cash_movements.py`. Natural key is `movement_id`.
  The amount is always positive; the direction comes from the
  type. A balance only says where an account ended up — the
  `DAILY_CASH_MOVEMENTS` view in `cash_movements_setup.sql`
  totals cash in, cash out and net movement per account, currency
  and day, and `CASH_MOVEMENT_RECONCILIATION` checks that the net
  signed movements between two balance snapshots explain the
  change in `CASH_BALANCES`: `MATCHED` within a cent, `BREAK`
  for a balance that moved for no booked reason, and
  `FIRST_SNAPSHOT` for the first snapshot rather than assuming it
  started from zero.
- **Depository holdings** — account, CUSIP, depository (DTC,
  FEDWIRE, EUROCLEAR, CLEARSTREAM), quantity, as-of date, loaded
  by `depository_holdings.py`. Natural key is account + CUSIP +
  depository + as-of date, so one holding split across two
  depositories on the same day is two rows. A booked position
  says how much an account holds, not where the securities are —
  and a delivery can only be made from the depository where the
  shares actually sit. The `DEPOSITORY_RECONCILIATION` view in
  `depository_holdings_setup.sql` checks that the depository
  quantities add back to the booked position for the same date:
  `MATCHED`, `BREAK` when both sides exist but differ,
  `MISSING_DEPOSITORY` when a position is booked but no
  depository reports holding it, and `NO_BOOKED_POSITION` when a
  depository holds shares the warehouse never booked — neither
  side is assumed to be zero. `HOLDINGS_BY_DEPOSITORY` values
  each account's holdings per depository at the latest close on
  or before the as-of date, with unpriced holdings counted and
  left out rather than valued at zero.
- **Data quality** — no new load: `data_quality.py` runs 15 checks
  against the loaded tables — duplicate keys, missing values, bad
  amounts and dates, trades and positions in CUSIPs that are not in
  `SECURITIES`, sells for more shares than the account held, holdings
  with no close price or a stale one, negative prices and cost basis,
  and overdrawn cash. A FAIL means the NAV, P&L and fails reports
  cannot be trusted until it is fixed; a WARN means something needs
  chasing but the numbers already loaded are still usable.

## Setup

```bash
pip install -r requirements.txt
cp .env.example .env
# fill in SNOWFLAKE_ACCOUNT, SNOWFLAKE_USER, SNOWFLAKE_PASSWORD
export $(grep -v '^#' .env | xargs)
```

Run the warehouse setup once in Snowsight:

```sql
-- snowflake_setup.sql: warehouse, database, schema, staging and
-- target tables, MERGE statements, POSITION_RECONCILIATION view,
-- and UNSETTLED_TRADES view
-- securities_setup.sql: SECURITIES staging table, MERGE, and the
-- UNMAPPED_CUSIPS view (CUSIPs used in the warehouse with no
-- security master row)
-- prices_setup.sql: PRICES staging and target tables, MERGE, and
-- the PRICE_MOVES view (daily change per CUSIP)
-- corporate_actions_setup.sql: CORPORATE_ACTIONS staging and target
-- tables, MERGE, and the INCOME_DUE view (cash owed per account)
-- cash_balances_setup.sql: CASH_BALANCES staging and target tables,
-- MERGE, and the CASH_POSITION view (latest balance per account,
-- flagged OVERDRAWN when negative)
-- fx_rates_setup.sql: FX_RATES staging and target tables, MERGE,
-- CASH_IN_USD (latest cash per account and currency converted to
-- USD, flagged MISSING_FX_RATE when no rate is loaded) and
-- ACCOUNT_CASH_USD (converted cash total per account)
-- settlement_fails_setup.sql: SETTLEMENT_FAILS detail view (aging,
-- fail value per trade) and SETTLEMENT_FAILS_BY_ACCOUNT summary
-- (fails and value at risk per account)
-- nav_setup.sql: POSITION_VALUATION (each holding at its latest
-- close, with unrealized gain/loss), ACCOUNT_NAV (holdings + cash
-- per account and date) and LATEST_NAV (the per-account NAV the
-- custody desk reports each morning)
-- pnl_setup.sql: REALIZED_PNL (gain/loss per SELL trade vs the
-- position's cost basis) and DAILY_PNL (unrealized + realized P&L
-- per account and date, with the change vs the previous day)
-- exposure_setup.sql: ACCOUNT_EXPOSURE (valued holdings per account
-- and asset class, with each class's share) and
-- HOLDING_CONCENTRATION (each holding's share of its account,
-- flagged CONCENTRATED at 25% or more)
-- cash_forecast_setup.sql: SETTLEMENT_CASH_FLOWS (upcoming buy and
-- sell settlements and income payments as signed cash flows) and
-- ACCOUNT_CASH_FORECAST (latest cash plus the next 7 days of flows
-- per account and currency, flagged SHORTFALL below zero)
-- cash_recon_setup.sql: BANK_BALANCES staging and target tables,
-- MERGE, CASH_RECONCILIATION (latest bank statement vs booked cash
-- per account and currency, flagged BREAK / MISSING_BOOKED /
-- MISSING_BANK_STATEMENT) and CASH_RECONCILIATION_SUMMARY
-- position_movements_setup.sql: POSITION_MOVEMENTS (each position
-- snapshot vs the previous one, change checked against trades
-- settled in between, flagged UNEXPLAINED / FIRST_SNAPSHOT) and
-- POSITION_MOVEMENT_SUMMARY (explained vs unexplained per date)
-- pledged_holdings_setup.sql: PLEDGED_HOLDINGS staging and target
-- tables, MERGE, FREE_HOLDINGS (booked vs pledged vs free quantity
-- per holding, flagged OVER_PLEDGED / NO_POSITION) and
-- PLEDGED_VALUE (pledges valued at the latest close, per account,
-- reason and counterparty)
-- settlement_instructions_setup.sql: SETTLEMENT_INSTRUCTIONS
-- staging and target tables, MERGE, ACTIVE_SETTLEMENT_INSTRUCTIONS
-- (the instruction in force today per account, depository and
-- currency) and ACCOUNTS_WITHOUT_SSI (accounts that have traded
-- with no active instruction)
-- cash_movements_setup.sql: CASH_MOVEMENTS staging and target
-- tables, MERGE, DAILY_CASH_MOVEMENTS (cash in, cash out and net
-- per account, currency and day) and
-- CASH_MOVEMENT_RECONCILIATION (net movements between balance
-- snapshots vs the change in CASH_BALANCES, flagged BREAK /
-- FIRST_SNAPSHOT)
-- accounts_setup.sql: ACCOUNTS staging and target tables, MERGE,
-- UNMAPPED_ACCOUNTS (account_ids used in the warehouse with no
-- master row) and ACCOUNT_ACTIVITY (latest trade / position /
-- cash per account, flagged CLOSED_WITH_ASSETS /
-- RESTRICTED_BUT_TRADING / NO_ACTIVITY)
-- depository_holdings_setup.sql: DEPOSITORY_HOLDINGS staging and
-- target tables, MERGE, DEPOSITORY_RECONCILIATION (depository
-- quantities vs the booked position per account, CUSIP and date,
-- flagged BREAK / MISSING_DEPOSITORY / NO_BOOKED_POSITION) and
-- HOLDINGS_BY_DEPOSITORY (holdings valued per account and
-- depository at the latest close)
```

## Run

```bash
# Check a file without touching Snowflake
python3 etl.py trades sample_trades.csv --validate-only

# See exactly what would load
python3 etl.py trades sample_trades.csv --dry-run

# Load for real
python3 etl.py trades sample_trades.csv
python3 etl.py positions sample_positions.csv
python3 etl.py prices sample_prices.csv
python3 etl.py corporate_actions sample_corporate_actions.csv
python3 etl.py cash_balances sample_cash_balances.csv
python3 fx_rates.py sample_fx_rates.csv
python3 cash_recon.py sample_bank_balances.csv
python3 pledged_holdings.py sample_pledged_holdings.csv
python3 accounts.py sample_accounts.csv
python3 settlement_instructions.py sample_settlement_instructions.csv
python3 cash_movements.py sample_cash_movements.csv
python3 depository_holdings.py sample_depository_holdings.csv

# Check the warehouse before the NAV is struck
python3 data_quality.py
```

## Validation

Every row is checked before loading: required columns, duplicate
trade_ids / positions / prices / action_ids / cash balances, side must be BUY or
SELL, cycle must be T+1 or T+2, action type must be DIVIDEND, COUPON
or SPLIT, currency must be a 3-letter code, quantity positive, price not negative, dates in
YYYY-MM-DD format, settlement date on or after trade date, and for
corporate actions ex date on or before record date on or before pay
date, for accounts a known account type and status with a
3-letter base currency, and for settlement instructions a known
depository and status with a 3-letter currency, and for cash
movements a known movement type with a positive amount (the
direction comes from the type), and for depository holdings a
known depository, a 9-character CUSIP and a quantity that is not
negative. A bad row stops the run with an error —
nothing is partially loaded.

## Data quality

Run `data_quality.py` after the daily loads and before the NAV is
struck. It runs 15 checks, one SQL count query each, and prints
PASS, FAIL or WARN per check with the number of rows breaking the
rule. A failing check also prints its SQL so the offending rows can
be found in Snowsight. Exit code is 1 when any FAIL check finds
rows. `--check <name>` runs one check, `--dry-run` prints the SQL
without touching Snowflake, and `--fail-on-warnings` also exits 1
on a WARN. FAIL covers duplicate trade_ids, positions, prices and
cash balances, missing values, quantity at or below zero, negative
price or cost basis, settlement before trade date, side or cycle
outside BUY/SELL and T+1/T+2, trades or positions in a CUSIP that
is not in `SECURITIES`, and a SELL for more shares than the account
held on the trade date. WARN covers holdings with no close price on
or before their as-of date, holdings whose latest close is more
than 7 days old, and accounts whose latest cash balance is
negative.

## Reconciliation

After a load, check `POSITION_RECONCILIATION` in Snowflake: it
compares each booked position against the quantity implied by
settled trades for that account and CUSIP. Any row with status
`BREAK` is a position break to investigate. `UNSETTLED_TRADES`
lists trades past their settlement date. `INCOME_DUE` shows the
dividend / coupon cash each account is owed, from its latest
position on or before each action's record date. `CASH_POSITION`
shows the latest cash balance per account and currency, so an
overdrawn account is caught before it funds a new buy.
`SETTLEMENT_FAILS` is the daily fails report: every trade past
its settlement date, aged into 1-3 / 4-7 / over 7 days with its
fail value, and `SETTLEMENT_FAILS_BY_ACCOUNT` shows which
accounts carry the most fails and value at risk. Fails in the
over-7-days bucket go to the settlements desk the same day.
`ACCOUNT_NAV` is the daily NAV: holdings valued at the latest
close plus cash, per account and as-of date. Check
`POSITION_VALUATION` for any holding flagged `UNPRICED` before
the NAV is reported — a missing price must be chased, not
assumed, and `LATEST_NAV` gives the per-account NAV the custody
desk reports each morning. `DAILY_PNL` is the daily P&L: the
unrealized move on holdings still held plus the realized gain or
loss from that day's sells, with the change vs the previous day,
so a losing day is visible before the NAV is struck.
`UNMAPPED_CUSIPS` lists any CUSIP in trades, positions, prices or
corporate actions with no row in `SECURITIES` — the security
master file must be reloaded before the NAV is struck, since a
holding with no master row cannot be classified by asset class
or currency for reporting. `CASH_IN_USD` converts each account's
latest cash balances to USD for the NAV; check it for any balance
flagged `MISSING_FX_RATE` and load that currency's rate before the
NAV is struck, since `ACCOUNT_CASH_USD` leaves unconverted balances
out of the total. `ACCOUNT_EXPOSURE` shows what each account's NAV
is riding on, by asset class, and `HOLDING_CONCENTRATION` flags any
account with a quarter or more of its valued holdings in one CUSIP
— review those before the morning report, since one halted name or
bad close moves the whole account. `ACCOUNT_CASH_FORECAST` projects
each account's cash 7 days out: latest balance plus buy settlements
due out, sell settlements and income due in. Any account flagged
`SHORTFALL` needs funding before its buys settle, or those trades
become settlement fails; `SETTLEMENT_CASH_FLOWS` shows exactly
which trades and income payments make up the forecast.

`CASH_RECONCILIATION` compares the latest bank statement against
the booked cash for the same date — every row not flagged
`MATCHED` is a cash break to clear before the NAV is struck, and
`CASH_RECONCILIATION_SUMMARY` shows how many accounts broke and
how much cash is in dispute. `POSITION_MOVEMENTS` is the daily
quantity check: every holding whose change since the previous
snapshot is not explained by trades that settled in between is
flagged `UNEXPLAINED` — clear those (checking `split_in_window`
first) before the NAV is struck, and use
`POSITION_MOVEMENT_SUMMARY` for the day's counts.
`FREE_HOLDINGS` is the delivery check: only the free quantity can
be sold or delivered, so clear any holding flagged `OVER_PLEDGED`
or `NO_POSITION` before promising a delivery against it, and use
`PLEDGED_VALUE` to see how much collateral value is tied up with
each counterparty. `UNMAPPED_ACCOUNTS` lists any account_id in
trades, positions, cash balances, bank balances or pledged
holdings with no row in `ACCOUNTS` — the account master file must
be reloaded before the NAV is struck, since holdings in an
unmapped account cannot be reported to a client.
`ACCOUNT_ACTIVITY` flags a closed account still holding assets
and a restricted account that traded in the last 7 days — clear
both with compliance before the morning report.
`ACCOUNTS_WITHOUT_SSI` lists accounts that have traded with no
active settlement instruction in force — chase the SSI with the
client or counterparty before the settlement date it shows, since
a trade with nowhere to settle becomes a settlement fail.
`CASH_MOVEMENT_RECONCILIATION` checks the cash ledger against
the balances: every snapshot not flagged `MATCHED` or
`FIRST_SNAPSHOT` is a balance that moved for no booked reason —
clear those before the NAV is struck, and use
`DAILY_CASH_MOVEMENTS` to see the day's cash in, cash out and net
per account.

`DEPOSITORY_RECONCILIATION` checks the book against
where the shares actually sit: every row not flagged `MATCHED`
is shares booked but held nowhere, or held but never booked —
clear those before promising a delivery, and use
`HOLDINGS_BY_DEPOSITORY` to see how much value sits at each
depository per account.

