import type { StatsDb } from "./db.js";
import { empty, error, readCappedText } from "./http.js";
import { MAX_BODY_BYTES, describeIssue, payloadSchema, toCountRows } from "./schema.js";

export interface IngestDeps {
  db: () => StatsDb;
  now?: () => Date;
}

/**
 * POST /api/ingest. The only header read is Content-Type. No IP, user agent,
 * cookie or identifier is looked at, logged or stored.
 */
export function createIngestHandler({ db, now = () => new Date() }: IngestDeps) {
  return async function handle(request: Request): Promise<Response> {
    if (request.method !== "POST") return error(405, "method not allowed", { Allow: "POST" });

    const contentType = request.headers.get("content-type") ?? "";
    if (!/^application\/json\s*(;|$)/i.test(contentType)) {
      return error(400, "content-type must be application/json");
    }

    const text = await readCappedText(request, MAX_BODY_BYTES);
    if (text === "too_large") return error(413, "body too large");
    if (text === "bad_encoding") return error(400, "body must be utf-8");

    let raw: unknown;
    try {
      raw = JSON.parse(text);
    } catch {
      return error(400, "invalid json");
    }

    const parsed = payloadSchema.safeParse(raw);
    if (!parsed.success) return error(400, describeIssue(parsed.error));

    try {
      await db().increment(toCountRows(parsed.data, now()));
    } catch {
      // Log a fixed string only; never the request or the driver error text.
      console.error("ingest: storage write failed");
      return error(500, "storage unavailable");
    }
    return empty(204);
  };
}
