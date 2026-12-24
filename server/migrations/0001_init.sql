-- Only totals are stored: no install IDs, IP addresses or per-user rows.
CREATE TABLE counts (
  day TEXT NOT NULL,
  metric TEXT NOT NULL,
  key TEXT NOT NULL,
  n INTEGER NOT NULL,
  PRIMARY KEY (day, metric, key)
) WITHOUT ROWID;

-- Releases that have been signed and uploaded. At most one is live: the one apps are offered.
CREATE TABLE releases (
  version TEXT PRIMARY KEY,
  payload TEXT NOT NULL,
  sig TEXT NOT NULL,
  live INTEGER NOT NULL DEFAULT 0,
  uploaded_at TEXT NOT NULL,
  pushed_at TEXT
);
