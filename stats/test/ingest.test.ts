import { describe, expect, it } from "vitest";
import type { StatsDb, SummaryRow } from "../lib/db.js";
import { createIngestHandler } from "../lib/ingest.js";
import { MAX_BODY_BYTES, type CountRow } from "../lib/schema.js";
import { createSummaryHandler, tokensMatch } from "../lib/summary.js";

class FakeDb implements StatsDb {
  writes: CountRow[][] = [];
  summaryRows: SummaryRow[] = [];
  async increment(rows: CountRow[]) {
    this.writes.push(rows);
  }
  async summary() {
    return this.summaryRows;
  }
}

const NOW = new Date("2026-12-07T15:30:00Z");

function setup() {
  const db = new FakeDb();
  const handle = createIngestHandler({ db: () => db, now: () => NOW });
  return { db, handle };
}

function post(body: unknown, contentType = "application/json"): Request {
  return new Request("https://stats.example/api/ingest", {
    method: "POST",
    headers: { "Content-Type": contentType },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

const validPayload = {
  v: 1,
  app: "0.1.0",
  os: "14.6.1",
  events: [
    { name: "scan", files: "1M-10M", bytes: "100GB-1TB", seconds: "30-60" },
    { name: "clean", kind: "Build output", cost: "Rebuild", rule: "node-modules", items: 3, freed: "1-10GB" },
    { name: "clean", kind: "Build output", cost: "Rebuild", rule: "node-modules", items: 2, freed: "1-10GB" },
  ],
};

describe("POST /api/ingest", () => {
  it("accepts a valid payload, stores only aggregates, returns 204", async () => {
    const { db, handle } = setup();
    const res = await handle(post(validPayload));
    expect(res.status).toBe(204);
    expect(db.writes).toHaveLength(1);
    expect(db.writes[0]).toEqual([
      {
        day: "2026-12-07", app: "0.1.0", os: "14.6", event: "scan",
        kind: "", cost: "", rule: "", bucketFiles: "1M-10M", bucketBytes: "100GB-1TB", bucketSeconds: "30-60",
        count: 1, items: 0,
      },
      {
        day: "2026-12-07", app: "0.1.0", os: "14.6", event: "clean",
        kind: "Build output", cost: "Rebuild", rule: "node-modules", bucketFiles: "", bucketBytes: "1-10GB", bucketSeconds: "",
        count: 2, items: 5,
      },
    ]);
  });

  it("rejects an unknown top-level field", async () => {
    const { db, handle } = setup();
    const res = await handle(post({ ...validPayload, userId: "abc" }));
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: "unknown field at body" });
    expect(db.writes).toHaveLength(0);
  });

  it("rejects an unknown field inside an event", async () => {
    const { db, handle } = setup();
    const events = [{ ...validPayload.events[0], path: "/Users/me" }];
    const res = await handle(post({ ...validPayload, events }));
    expect(res.status).toBe(400);
    expect(db.writes).toHaveLength(0);
  });

  it.each([
    ["rule with a path", { rule: "/Users/me/project/node_modules" }],
    ["rule with traversal", { rule: "../etc" }],
    ["kind as free text", { kind: "/Users/me/Library/Caches" }],
    ["items out of range", { items: 10_001 }],
    ["items not an integer", { items: 1.5 }],
  ])("rejects %s", async (_label, override) => {
    const { db, handle } = setup();
    const events = [{ ...validPayload.events[1], ...override }];
    const res = await handle(post({ ...validPayload, events }));
    expect(res.status).toBe(400);
    expect(db.writes).toHaveLength(0);
  });

  it.each([
    ["app", { app: "0.1.0-beta" }],
    ["os", { os: "macOS 14" }],
    ["version", { v: 2 }],
  ])("rejects a bad %s", async (_label, override) => {
    const { handle } = setup();
    const res = await handle(post({ ...validPayload, ...override }));
    expect(res.status).toBe(400);
  });

  it("rejects an unknown event name", async () => {
    const { handle } = setup();
    const res = await handle(post({ ...validPayload, events: [{ name: "crash", files: "<10K" }] }));
    expect(res.status).toBe(400);
  });

  it("rejects more than 50 events", async () => {
    const { handle } = setup();
    const events = Array.from({ length: 51 }, () => validPayload.events[0]);
    const res = await handle(post({ ...validPayload, events }));
    expect(res.status).toBe(400);
  });

  it("rejects an empty event list", async () => {
    const { handle } = setup();
    const res = await handle(post({ ...validPayload, events: [] }));
    expect(res.status).toBe(400);
  });

  it("returns 413 for a body over 8 KB", async () => {
    const { db, handle } = setup();
    const body = JSON.stringify({ ...validPayload, pad: "x".repeat(MAX_BODY_BYTES) });
    const res = await handle(post(body));
    expect(res.status).toBe(413);
    expect(db.writes).toHaveLength(0);
  });

  it("returns 400 for malformed JSON", async () => {
    const { handle } = setup();
    const res = await handle(post("{not json"));
    expect(res.status).toBe(400);
  });

  it("returns 400 for a non-JSON content type", async () => {
    const { handle } = setup();
    const res = await handle(post(validPayload, "text/plain"));
    expect(res.status).toBe(400);
  });

  it("returns 405 for non-POST methods", async () => {
    const { handle } = setup();
    const res = await handle(new Request("https://stats.example/api/ingest", { method: "GET" }));
    expect(res.status).toBe(405);
    expect(res.headers.get("allow")).toBe("POST");
  });

  it("returns 500 without leaking driver errors when storage fails", async () => {
    const handle = createIngestHandler({
      db: () => ({
        increment: async () => {
          throw new Error("connection to 10.0.0.1 refused");
        },
        summary: async () => [],
      }),
    });
    const res = await handle(post(validPayload));
    expect(res.status).toBe(500);
    expect(await res.text()).not.toContain("10.0.0.1");
  });
});

describe("GET /api/summary", () => {
  const TOKEN = "s3cret-token";

  function summarySetup(token: string | undefined = TOKEN) {
    const db = new FakeDb();
    db.summaryRows = [{ event: "clean", kind: "Build output", cost: "Rebuild", count: 4, items: 9 }];
    const handle = createSummaryHandler({ db: () => db, adminToken: () => token });
    return handle;
  }

  const get = (auth?: string) =>
    new Request("https://stats.example/api/summary", auth ? { headers: { Authorization: auth } } : {});

  it("returns aggregates with the right bearer token", async () => {
    const res = await summarySetup()(get(`Bearer ${TOKEN}`));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      days: 30,
      rows: [{ event: "clean", kind: "Build output", cost: "Rebuild", count: 4, items: 9 }],
    });
  });

  it.each([
    ["no header", undefined],
    ["wrong token", "Bearer nope"],
    ["wrong scheme", `Basic ${TOKEN}`],
  ])("returns 401 with %s", async (_label, auth) => {
    const res = await summarySetup()(get(auth));
    expect(res.status).toBe(401);
  });

  it("fails closed when STATS_ADMIN_TOKEN is unset", async () => {
    const res = await summarySetup(undefined)(get("Bearer "));
    expect(res.status).toBe(401);
  });

  it("returns 405 for non-GET methods", async () => {
    const res = await summarySetup()(new Request("https://stats.example/api/summary", { method: "POST" }));
    expect(res.status).toBe(405);
  });

  it("compares tokens of different lengths without throwing", () => {
    expect(tokensMatch("a", "a-much-longer-token")).toBe(false);
    expect(tokensMatch(TOKEN, TOKEN)).toBe(true);
  });
});
