# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Sheetfolio is a single-user Elixir/Phoenix portfolio dashboard. It reads holdings from a Google Sheet, reconstructs the operation history from MyInvestor confirmation emails in Gmail, fetches market prices, and stores daily snapshots in MongoDB Atlas. Deployed on Fly.io (`sheetfolio.fly.dev`, Amsterdam). There is no Ecto/SQL database. Tests cover the pure calculation layer only (money parsing, position replay, Urbanitae rollups); everything involving the UI or an external API is verified by running the app.

## Commands

- `make run` — start the app locally with `iex -S mix phx.server`. Required: it loads secrets from `.env` (Google credentials, `SPREADSHEET_ID`, `MONGODB_URI`, Gmail/Wise tokens). A bare `mix phx.server` will crash in `runtime.exs`.
- `mix credo` — lint; must stay clean (see Quality gate).
- `mix compile --warnings-as-errors` — quick sanity check; must stay clean.
- `mix test` — pure-function tests. Needs no secrets: the test env starts no services (`start_services: false`), and `runtime.exs` skips its secret lookups there.
- `mix assets.build` — esbuild bundle of `assets/js/app.js` (there is no npm build; charts are hand-rolled JS/SVG in LiveView hooks).
- `mix parse_myinvestor_emails` — dry run: fetch and parse all MyInvestor operation emails.
- `mix wise_operations [days]` — dry run: fetch Wise balances and activities (needs `.env`, so use `make wise-operations`).
- `mix parse_urbanitae_emails` — dry run: fetch and parse the Urbanitae inbox, reconciled against `urbanitae_transactions` (needs `.env`, so use `make urbanitae-emails`).
- `fly deploy` — deploy to production.
- One-off backfills live in `scripts/*.exs` (run with `mix run`). Any that pass placeholder rates to `Positions` must go through `Positions.pinned!/1`.

CI (GitHub Actions) runs `mix compile --warnings-as-errors`, `mix credo`, `mix test`, `mix hex.audit`, and `mix sobelow --config` — run all of them locally before committing (see Quality gate).

## End-of-task routine
When a task that changed code is complete and verified, always finish by:

1. Making exactly one git commit for the task (don't batch unrelated tasks into it).
2. Running `fly deploy` and checking production stays healthy.
3. Pushing to GitHub (`git push origin master`).

This is standing authorization — don't ask for confirmation.

A Stop hook in `.claude/settings.json` blocks ending the turn while the working tree is dirty.

## Quality gate
Before every commit, run the same checks CI does and fix anything they flag: `mix compile --warnings-as-errors`, `mix credo`, `mix test`, `mix sobelow --config`, and `mix hex.audit`. `mix hex.audit` only reports security advisories on Hex 2.6+, so keep the local Hex current (`mix local.hex --force`); an older Hex passes locally while CI fails.

`mix credo` must stay clean before committing (also enforced in CI). `.credo.exs` loads a custom check, `Sheetfolio.Checks.NestedCase` (`checks/nested_case.ex`), which forbids a `case` nested inside another `case` — extract the inner one into a function with one clause per pattern.

## Architecture

### Supervision tree (`lib/sheetfolio/application.ex`)
- **Goth** — Google service-account auth for the Sheets API (Gmail uses a separate OAuth refresh-token flow in `GmailClient`).
- **Mongo** (`:mongo`) — MongoDB Atlas; collections include `portfolio_snapshots`, `cash_snapshots`, `wise_activities`.
- **`EarningsServer`** — caches current/historical prices and FX rates; LiveViews request computations via `cast` with a `caller_pid` and receive results as messages (async, non-blocking UI).
- **`OperationsServer`** — at boot, serves the operation history from the cached MyInvestor emails, then syncs new ones in a task (and daily at 21:30 UTC). The network work (Gmail, Yahoo, Sheets) stays in that task, because every page calls this process. `get_operations/1` blocks until loaded; `reload/0` refetches.
- **`SnapshotRecorder`** — writes a per-position portfolio snapshot to Mongo at boot and daily at 22:00 UTC; upserts by date.
- **`EquitoEmailSync`** — at boot and daily at 12:00 UTC, parses Equito's monthly rent emails (`EquitoParser`) and inserts the RENTA/RET. FISCAL rows `equito_transactions` lacks. Purchases aren't emailed, so they still come from screenshots.
- **`UrbanitaeEmailSync`** — refreshes the Urbanitae email cache (`urbanitae_emails`) at boot and daily at 23:00 UTC; only unseen Gmail ids are downloaded. `UrbanitaePending` derives what those emails mention but `urbanitae_transactions` lacks, and `/urbanitae` shows it as a banner.

- **`HealthMonitor`** — hourly, runs `DataHealth` over every source and keeps the worst status for the marker on the gear icon; `/control` shows the full table. Syncs report their outcome through `JobRuns`. A new data source should get a row in `DataHealth`.
- **`LoginCodes`** — one-time codes for the second login step, in memory. `/login` checks the password, `TelegramClient` sends the code, `/login/code` checks it.
- **`LoginThrottle`** — counts wrong passwords and codes in memory and blocks `/login` per address (`fly-client-ip`) and globally.

### Data flow
1. `GmailClient` searches MyInvestor confirmation emails; `MyinvestorParser` extracts operations (buys, sells, traspasos).
2. `SyntheticOperations` (hardcoded ops missing from Gmail) and `OperationOverrides` (per-`{fecha, isin}` corrections, `skip: true` to exclude) patch the parsed history. This is the standard mechanism when an email is missing or wrong — add entries there, don't special-case downstream.
3. `Positions` replays operations into per-ISIN positions using average-cost basis and computes realized P&L events (sells beyond recorded buy history are "uncovered" and realize nothing).
   `Returns` turns the same operations (`Positions.cash_flows/3`) plus dividends into XIRR. Its flows should reconcile with realized + unrealized + dividends, which is the check to run if it changes.
   `HistoricalFx` pins each foreign-priced operation to its own day's EUR/USD and EUR/CAD, kept in `fx_rates` so a Yahoo outage can't undo them. `HoldingsCheck` then compares the replay with the `Participaciones` sheet as of the sheet's date, and reports differences on `/control`.
   `TaxGains` is the FIFO view for the IRPF, separate from the average cost in `Positions`. The two must satisfy gain - cost held = same total, and a difference on one closed position is normal when a traspaso moved lots.
   `MonthlyEarnings` is the per-asset, per-month table on `/earnings/monthly`: the change in value less cost, plus realized and dividends, with units and cost replayed rather than read from snapshots.
4. `PriceFetcher` resolves ISIN → ticker (Yahoo Finance search, OpenFIGI fallback) and fetches EUR prices; `lib/sheetfolio/prices_api/` holds the Yahoo/Stooq/OpenFIGI clients. Problem ISINs are handled via `@ticker_overrides` / `@stooq_overrides` in `PriceFetcher`.
5. `GoogleSheetsClient` reads the spreadsheet; `Urbanitae` derives a manual position from spreadsheet columns. ISINs come from the parsed emails, not from the sheet.
6. `UrbanitaeParser` reads the three transactional Urbanitae emails (investment, funding close, distribution). Distributions never state the amount received, so they can only flag that a Movimientos screenshot is owed — they are never written as transactions.
7. `WiseClient` + `WiseExpenses` pull spending by category from the Wise activities endpoint (statements/SCA are unavailable for personal accounts), caching activity details in Mongo.

### Web layer (`lib/sheetfolio_web/`)
- Everything is LiveView; routes in `router.ex`. All pages sit behind `AuthPlug` (`APP_PASSWORD`, then a code sent to Telegram). Production won't boot without `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID`; locally, leaving them unset skips the code. `LoginSession` expires logins after 90 days on the server, and is mounted on every LiveView.
- Routes under the `live_session :authenticated` block mount `LoadingHook`, which redirects to `/loading` until `OperationsServer` has finished its boot load. Pages that need operation history belong inside that block.
- `POST /mcp` serves the Model Context Protocol (stateless Streamable HTTP, JSON responses only) for AI clients. It sits outside the browser pipeline behind `McpAuthPlug`, a bearer token checked against `MCP_TOKEN` (unset refuses everything). `Sheetfolio.Mcp.Server` is the JSON-RPC layer; `Sheetfolio.Mcp.Tools` holds the tools, which must stay read-only.
- LiveViews are self-contained: markup, inline CSS, and chart JS live in each `*_live.ex` file. Follow that pattern rather than extracting shared components.

## Conventions

- Spreadsheet/domain vocabulary is Spanish (`fecha`, `precio`, `cantidad`, `importe`, `traspaso`, "Reembolso"/"Suscripción"); dates are `dd/mm/yyyy` strings. Keep field names consistent with `MyinvestorParser` output.
- No `try/rescue`; no `with` nested inside `case` — use function clauses instead.
- Amounts are parsed from strings like `"1499.91 EUR"`; prices are converted to EUR using FX rates from `EarningsServer`.
- Numbers shown on a page go through `SheetfolioWeb.NumberFormat` (`1.234.567,89`), and chart labels through the `number`/`euros`/`tick` helpers in `app.js`. MCP tools keep plain numbers.
