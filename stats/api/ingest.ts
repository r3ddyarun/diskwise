import { getDb } from "../lib/db.js";
import { createIngestHandler } from "../lib/ingest.js";

const handle = createIngestHandler({ db: getDb });

export default {
  fetch(request: Request) {
    return handle(request);
  },
};
