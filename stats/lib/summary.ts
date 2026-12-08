import { createHash, timingSafeEqual } from "node:crypto";
import type { StatsDb } from "./db.js";
import { error, json } from "./http.js";

export const SUMMARY_DAYS = 30;

export interface SummaryDeps {
  db: () => StatsDb;
  adminToken: () => string | undefined;
}

/**
 * Constant-time comparison. Both sides are hashed first so that neither the
 * contents nor the length of the expected token leak through timing.
 */
export function tokensMatch(given: string, expected: string): boolean {
  const a = createHash("sha256").update(given).digest();
  const b = createHash("sha256").update(expected).digest();
  return timingSafeEqual(a, b);
}

/** GET /api/summary, behind `Authorization: Bearer $STATS_ADMIN_TOKEN`. */
export function createSummaryHandler({ db, adminToken }: SummaryDeps) {
  return async function handle(request: Request): Promise<Response> {
    if (request.method !== "GET") return error(405, "method not allowed", { Allow: "GET" });

    const expected = adminToken();
    const header = request.headers.get("authorization") ?? "";
    const match = /^Bearer (.+)$/.exec(header);
    // Fail closed when the token is unset or empty.
    if (!expected || !match?.[1] || !tokensMatch(match[1], expected)) {
      return error(401, "unauthorized", { "WWW-Authenticate": "Bearer" });
    }

    try {
      const rows = await db().summary(SUMMARY_DAYS);
      return json(200, { days: SUMMARY_DAYS, rows });
    } catch {
      console.error("summary: storage read failed");
      return error(500, "storage unavailable");
    }
  };
}
