import { z } from "zod";

// Every string the client can send is drawn from a closed enum or a short,
// anchored pattern. There is no free-text field anywhere in the payload, so
// file names, paths, user names and similar can never reach storage.

export const FILE_BUCKETS = ["<10K", "10K-100K", "100K-1M", "1M-10M", "10M+"] as const;
export const BYTE_BUCKETS = ["<1GB", "1-10GB", "10-100GB", "100GB-1TB", "1TB+"] as const;
export const SECOND_BUCKETS = ["<10", "10-30", "30-60", "60-120", "120+"] as const;
export const COSTS = ["Free", "Rebuild", "Re-download", "Loss"] as const;
export const KINDS = [
  "Build output",
  "Package cache",
  "Git worktree",
  "Git repo",
  "Docker data",
  "Xcode",
  "App cache",
  "App data",
  "Cloud-synced",
  "Toolchain",
  "AI models",
  "Logs",
  "Trash",
  "Personal media",
  "Installer",
  "Old download",
  "iOS backup",
  "Large old file",
  "Untagged",
] as const;

export const MAX_BODY_BYTES = 8 * 1024;
export const MAX_EVENTS = 50;

const scanEvent = z.strictObject({
  name: z.literal("scan"),
  files: z.enum(FILE_BUCKETS),
  bytes: z.enum(BYTE_BUCKETS),
  seconds: z.enum(SECOND_BUCKETS),
});

const cleanEvent = z.strictObject({
  name: z.literal("clean"),
  kind: z.enum(KINDS),
  cost: z.enum(COSTS),
  rule: z.string().regex(/^[a-z0-9-]{1,48}$/),
  items: z.number().int().min(1).max(10_000),
  freed: z.enum(BYTE_BUCKETS),
});

export const eventSchema = z.discriminatedUnion("name", [scanEvent, cleanEvent]);

export const payloadSchema = z.strictObject({
  v: z.literal(1),
  app: z.string().regex(/^\d{1,4}\.\d{1,4}\.\d{1,4}$/),
  os: z.string().regex(/^\d{1,3}\.\d{1,3}(\.\d{1,3})?$/),
  events: z.array(eventSchema).min(1).max(MAX_EVENTS),
});

export type Payload = z.infer<typeof payloadSchema>;
export type StatsEvent = z.infer<typeof eventSchema>;

/** One row of `daily_counts`, keyed by every column except count/items. */
export interface CountRow {
  day: string; // YYYY-MM-DD (UTC)
  app: string;
  os: string; // major.minor only
  event: string;
  kind: string;
  cost: string;
  rule: string;
  bucketFiles: string;
  bucketBytes: string;
  bucketSeconds: string;
  count: number;
  items: number;
}

/** "14.6.1" -> "14.6". Patch versions are dropped before storage. */
export function majorMinor(os: string): string {
  const [major, minor] = os.split(".");
  return `${major}.${minor}`;
}

export function utcDay(now: Date): string {
  return now.toISOString().slice(0, 10);
}

/**
 * Collapse a validated payload into counter increments. Events that share a
 * key are merged here, so the upsert never touches the same row twice in one
 * statement.
 */
export function toCountRows(payload: Payload, now: Date): CountRow[] {
  const day = utcDay(now);
  const os = majorMinor(payload.os);
  const rows = new Map<string, CountRow>();

  for (const e of payload.events) {
    const base =
      e.name === "scan"
        ? { kind: "", cost: "", rule: "", bucketFiles: e.files, bucketBytes: e.bytes, bucketSeconds: e.seconds, items: 0 }
        : { kind: e.kind, cost: e.cost, rule: e.rule, bucketFiles: "", bucketBytes: e.freed, bucketSeconds: "", items: e.items };

    const row: CountRow = { day, app: payload.app, os, event: e.name, count: 1, ...base };
    const key = JSON.stringify([row.event, row.kind, row.cost, row.rule, row.bucketFiles, row.bucketBytes, row.bucketSeconds]);
    const existing = rows.get(key);
    if (existing) {
      existing.count += 1;
      existing.items += row.items;
    } else {
      rows.set(key, row);
    }
  }
  return [...rows.values()];
}

/** Short, client-safe description of the first validation problem. */
export function describeIssue(error: z.ZodError): string {
  const issue = error.issues[0];
  if (!issue) return "invalid payload";
  const path = issue.path.length ? issue.path.join(".") : "body";
  if (issue.code === "unrecognized_keys") return `unknown field at ${path}`;
  return `invalid value at ${path}`;
}
