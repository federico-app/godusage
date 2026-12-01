-- Claude usage sync (see claudeUsageSync.ts). Teammates who use one Claude account share its usage
-- readings, so only one Mac per account calls Anthropic's usage endpoint about every 15 minutes and the
-- others reuse its reading. One row per account fingerprint per Mac: its latest reading and reset-grant
-- status, the lease it holds while it fetches, and the block after Anthropic rate-limited the account.
-- `grants` holds the reset-grant status, or JSON null for "checked, not in the program"; SQL NULL with a
-- NULL `grants_checked_at` means never checked. Rows not updated for 8 days are deleted on each write.
-- `blocked_at` is when a 429 set the block: an ok reading clears only blocks set before it was taken.
-- Signing out of a Mac deletes its rows, and deleting the account cascades.
CREATE TABLE claude_usage_sync (
  account_key TEXT NOT NULL,
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  reading JSONB,
  observed_at TEXT,
  grants JSONB,
  grants_checked_at TEXT,
  lease_until TEXT,
  blocked_until TEXT,
  blocked_at TEXT,
  consecutive_429 INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (account_key, user_id, device_id)
);
CREATE INDEX claude_usage_sync_user ON claude_usage_sync(user_id);
CREATE INDEX claude_usage_sync_updated ON claude_usage_sync(updated_at);
