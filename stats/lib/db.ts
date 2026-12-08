import { neon } from "@neondatabase/serverless";
import type { CountRow } from "./schema.js";

export interface SummaryRow {
  event: string;
  kind: string;
  cost: string;
  count: number;
  items: number;
}

/** The only storage surface the handlers see. Tests pass a fake. */
export interface StatsDb {
  increment(rows: CountRow[]): Promise<void>;
  summary(days: number): Promise<SummaryRow[]>;
}

// One statement per request: unnest() turns parallel arrays into rows, and
// ON CONFLICT adds to the existing counters. Rows are pre-merged by key in
// toCountRows, so no row is hit twice within the statement.
const INCREMENT_SQL = `
INSERT INTO daily_counts
  (day, app, os, event, kind, cost, rule, bucket_files, bucket_bytes, bucket_seconds, count, items)
SELECT * FROM unnest(
  $1::date[], $2::text[], $3::text[], $4::text[], $5::text[], $6::text[],
  $7::text[], $8::text[], $9::text[], $10::text[], $11::int[], $12::int[]
)
ON CONFLICT (day, app, os, event, kind, cost, rule, bucket_files, bucket_bytes, bucket_seconds)
DO UPDATE SET
  count = daily_counts.count + EXCLUDED.count,
  items = daily_counts.items + EXCLUDED.items
`;

const SUMMARY_SQL = `
SELECT event, kind, cost,
       SUM(count)::bigint AS count,
       SUM(items)::bigint AS items
FROM daily_counts
WHERE day > (now() AT TIME ZONE 'UTC')::date - $1::int
GROUP BY event, kind, cost
ORDER BY event, count DESC, kind, cost
`;

export function createNeonDb(databaseUrl: string): StatsDb {
  const sql = neon(databaseUrl);

  return {
    async increment(rows) {
      if (rows.length === 0) return;
      await sql.query(INCREMENT_SQL, [
        rows.map((r) => r.day),
        rows.map((r) => r.app),
        rows.map((r) => r.os),
        rows.map((r) => r.event),
        rows.map((r) => r.kind),
        rows.map((r) => r.cost),
        rows.map((r) => r.rule),
        rows.map((r) => r.bucketFiles),
        rows.map((r) => r.bucketBytes),
        rows.map((r) => r.bucketSeconds),
        rows.map((r) => r.count),
        rows.map((r) => r.items),
      ]);
    },

    async summary(days) {
      const result = (await sql.query(SUMMARY_SQL, [days])) as Array<Record<string, unknown>>;
      return result.map((r) => ({
        event: String(r.event),
        kind: String(r.kind),
        cost: String(r.cost),
        count: Number(r.count),
        items: Number(r.items),
      }));
    },
  };
}

let cached: StatsDb | undefined;

/** Lazily builds the Neon client from DATABASE_URL on first use. */
export function getDb(): StatsDb {
  if (!cached) {
    const url = process.env.DATABASE_URL;
    if (!url) throw new Error("DATABASE_URL is not set");
    cached = createNeonDb(url);
  }
  return cached;
}
