# Diskwise stats

A small ingestion service for Diskwise's opt-in anonymous usage stats. The app posts a batch of events; the service validates them against a closed schema and adds them to daily counters in Postgres. Two Vercel Functions, no framework.

## What is stored

One table, `daily_counts` (see `schema.sql`). Each row is a counter for one UTC day and one combination of:

- app version (`0.1.0`) and macOS major.minor (`14.6`; the patch number is dropped)
- event name (`scan` or `clean`)
- for `clean`: category, cost, rule id, and a freed-space bucket
- for `scan`: file-count, size and duration buckets

plus `count` (how many events) and `items` (total items cleaned). A request never creates a row of its own; it only adds to these totals.

## What is not stored, logged or read

No IP addresses, user agents, cookies, device or install IDs, file names or paths. The ingest handler reads one request header, `Content-Type`, and nothing else. Every string in the payload comes from a fixed list or a short anchored pattern (rule ids are `^[a-z0-9-]{1,48}$`), so there is no field that free text could travel in. Unknown fields are rejected. Bodies are capped at 8 KB and 50 events. Errors are logged as fixed strings, never with request data.

One caveat: Vercel's own edge request logs record client IPs for every deployment, outside this code's control. They are short-lived and visible only to the project's team, but if that matters, keep log drains off for this project.

## API

`POST /api/ingest` takes the JSON contract described in `lib/schema.ts` and answers 204 on success, 400 with `{"error": "..."}` on a validation failure, 405 for other methods and 413 for oversized bodies.

`GET /api/summary` returns the last 30 days grouped by event, kind and cost. It needs `Authorization: Bearer $STATS_ADMIN_TOKEN` and answers 401 otherwise, including when the token is not configured.

## Environment

| Variable | Purpose |
| --- | --- |
| `DATABASE_URL` | Postgres connection string. The Vercel Marketplace Neon integration sets it. |
| `STATS_ADMIN_TOKEN` | Bearer token for `/api/summary`. Generate with `openssl rand -hex 32`. |

## Develop

```sh
pnpm install
pnpm test        # vitest, uses an in-memory fake db
pnpm tsc --noEmit
```

## Deploy (later)

From this folder:

```sh
vercel link                      # create or pick the project; set Root Directory to `stats`
vercel integration add neon      # or add Neon from the Marketplace tab; sets DATABASE_URL
vercel env add STATS_ADMIN_TOKEN production
vercel env pull .env.local       # to run the DDL locally
psql "$(grep ^DATABASE_URL= .env.local | cut -d= -f2- | tr -d '"')" -f schema.sql
vercel deploy --prod
```

Then smoke-test it:

```sh
curl -i -X POST https://<host>/api/ingest -H 'Content-Type: application/json' \
  -d '{"v":1,"app":"0.1.0","os":"14.6","events":[{"name":"scan","files":"1M-10M","bytes":"100GB-1TB","seconds":"30-60"}]}'
curl -H "Authorization: Bearer $STATS_ADMIN_TOKEN" https://<host>/api/summary
```

The service has no rate limiting. If abuse shows up, add a Vercel Firewall rate-limit rule on `/api/ingest`; that runs at the edge and needs no change here.
