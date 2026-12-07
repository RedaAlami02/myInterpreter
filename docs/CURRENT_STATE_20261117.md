# Current state — 2026-11-17

Authoritative summary of how myInterpreter gets its data today, what runs
automatically, and what is known to be open. Older design documents in `docs/`
describe the migration history; where they disagree with this page, this page
wins.

## Stack

| Layer | What runs |
|---|---|
| Site | PHP 8 on InfinityFree (`myinterpreter.infinityfree.me`), deployed by FTP from `master` via `php-runtime-deploy.yml` / `deploy.py` |
| Database | Supabase Postgres + PostgREST. Service role is read-only on public tables; every write goes through a `SECURITY DEFINER` RPC |
| Automation | GitHub Actions (capture → publish → audit), started by Supabase `pg_cron` dispatches. GitHub disables schedules after 60 days without repository activity; `keepalive.yml` commits weekly to prevent that |
| App | Flutter client in `myinterpreter_app/`, reading the same Supabase project |
| Retired | Appwrite. `core/Appwrite.php` is now a compatibility shim that throws on direct writes and routes reads to Supabase. Anything still calling the Appwrite REST API directly is a bug |

## Data flow

```
casablanca-bourse.com  ─┐
medias24.com           ─┼→ capture (Actions) → snapshot.json/actions.json
cdgcapitalbourse.ma    ─┘        │
                                 ▼
                 service-role RPCs (validate digest, mapping, freshness)
                                 │
      ┌──────────────┬───────────┼──────────────┬───────────────┐
      ▼              ▼           ▼              ▼               ▼
 latest_prices   dividends   market_orderbooks  public.data   format.isin
      │              │           │              │               │
   pages/app      pages/app   company page   charts, MASI,   Medias24 keys
                                              screener, trend
```

`public.data` is the daily history table. It had **no writer** between the
Appwrite scraper retirement and 2026-11-17, which is why charts and the screener
stopped at 21 October while prices stayed current. `apply_exchange_history` now
writes it from the same capture as prices.

## What runs automatically

| Workflow | Schedule (UTC) | Writes |
|---|---|---|
| `exchange-price-publication.yml` | pg_cron dispatch at :05/:20/:35/:50, 08–15, and :00/:30, 16–20, weekdays, with `force: false` | `latest_prices`, `public.data`, `dividends`, daily valuations |
| `exchange-orderbook-publication.yml` | pg_cron dispatch every 15 min, 08–15:45, weekdays | `market_orderbooks` |
| `exchange-orderbook-identities.yml` | weekdays 07:40 (GitHub cron) | `format.isin` |
| `market-health.yml` | daily 06:30 and weekdays 16:15 | nothing (audit; exits non-zero on stale prices/history or a missing session) |
| `exchange-reconciliation.yml` | monthly, 1st 06:17 | stages annual candidates; optional share apply |
| `prediction-shadow.yml` | 21:15 and 22:45 weekdays, 07:20 Mon–Sat | shadow prediction ledgers |
| `keepalive.yml` | Mondays 05:00 | `.github/keepalive.txt` commit |
| `database-snapshot.yml` | monthly, 1st 03:30 | nothing in the database; uploads a data-only dump and commits a manifest |

Price and order-book runs are started by Supabase `pg_cron`
(`migrations/supabase/20261127_supabase_cron_dispatch.sql`), which POSTs to
GitHub's dispatch API. The workflows also carry their own GitHub crons, but
GitHub's scheduler delivers those hours late or not at all — on 2026-12-07 none
of the price workflow's 32 intraday slots produced a run — so treat pg_cron as
the dispatcher and the GitHub crons as a bonus. A Cloudflare Worker keeps only
a 22:00 alert. Both schedulers have failed silently before, so
`tools/check_publication_liveness.py` runs in the health job and fails when the
exchange's own last session has no published history.

Database snapshots cover the public market tables only. Restoring is manual and
documented in the runbook: an automatic restore into production would be
destructive.

Scheduled jobs are gated by repository variables
(`EXCHANGE_PRICE_PUBLICATION_ENABLED`, `EXCHANGE_ORDERBOOK_PUBLICATION_ENABLED`,
`MARKET_HEALTH_ENABLED`, `EXCHANGE_RECONCILIATION_ENABLED`, `MIGRATIONS_ENABLED`,
`EXCHANGE_WRITES_ENABLED`, `EXCHANGE_DIVIDEND_PUBLICATION_ENABLED`). A missing
variable produces a green no-op run — check it first when a feed stops.

## Freshness contract

- Prices: `latest_prices.date` is the publication time; health fails when it is
  older than `--max-age-days` (7). Untraded instruments keep their last traded
  date.
- Valuations: `public.benefits` gets one row per owner and Casablanca day, from
  the published closes, after every price publication and on first visit. A
  historical day is only recomputed when the owner did not trade after it.
- History: one row per company per Casablanca trading day in `public.data`.
- Order books: only changed books are stored; intraday changes kept 7 days,
  then one close per day for 400 days.
- Dividends: combined per company and payment year; `confirmed` means the AGM
  has published the ex-date.

## Repository and deployment

Until 2026-11-17 the repository did not match production: `master` still held
the Appwrite client while the live site ran an uncommitted Supabase rewrite.
That work (547 files, including `core/SupabaseSession.php`-era helpers,
automation modules, migrations, tests and the Flutter client) is now committed
and merged into `master` (merge commit `e3d885e`). Deploying from `master` is
therefore safe again. `design-review/screenshots/` and `research/` stay local
(they are ignored; screenshots can contain signed-in views).

## Known open issues

See [BUGFIX_LOG_20261117.md](BUGFIX_LOG_20261117.md). Remaining highest-impact
items: the dividend `(c_name, year)` unique index conflicts with the per-type
projection writer; the share RPC falls back to a free-text company name; a
replayed share report can revert a newer share count; price rows are stamped at
fetch time; and the dashboard hides a failed load behind zeros.
