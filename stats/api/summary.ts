import { getDb } from "../lib/db.js";
import { createSummaryHandler } from "../lib/summary.js";

const handle = createSummaryHandler({
  db: getDb,
  adminToken: () => process.env.STATS_ADMIN_TOKEN,
});

export default {
  fetch(request: Request) {
    return handle(request);
  },
};
