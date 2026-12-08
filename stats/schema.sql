-- Diskwise anonymous stats. One table of daily counters; no raw events.
-- Every key column defaults to '' so the composite primary key never holds NULL
-- and the upsert in lib/db.ts can match rows exactly.

CREATE TABLE IF NOT EXISTS daily_counts (
  day            date    NOT NULL,
  app            text    NOT NULL,
  os             text    NOT NULL,
  event          text    NOT NULL,
  kind           text    NOT NULL DEFAULT '',
  cost           text    NOT NULL DEFAULT '',
  rule           text    NOT NULL DEFAULT '',
  bucket_files   text    NOT NULL DEFAULT '',
  bucket_bytes   text    NOT NULL DEFAULT '',
  bucket_seconds text    NOT NULL DEFAULT '',
  count          integer NOT NULL DEFAULT 0,
  items          integer NOT NULL DEFAULT 0,
  PRIMARY KEY (day, app, os, event, kind, cost, rule, bucket_files, bucket_bytes, bucket_seconds)
);
