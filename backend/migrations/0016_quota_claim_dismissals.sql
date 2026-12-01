-- Inferred claimed resets a team owner marked as not a reset (see claimDismissals.ts). A Mac infers a
-- claim from a sharp drop in a weekly limit's share with the same reset time, which a plan switched
-- down and back up between two readings also causes. Each Mac keeps its inferred claims and uploads
-- them again, so the dismissal lives per team and the server leaves the matching claim out wherever
-- it merges a window (the same account and window end within an hour, the claim's span, from the last
-- reading before the drop to the first after it, overlapping with 30 minutes to spare). Rows go with
-- their team, and after the 13 months quota windows are kept (quota.ts).
CREATE TABLE quota_claim_dismissals (
  team_id TEXT NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
  provider TEXT NOT NULL,
  account_key TEXT NOT NULL,
  window_ends_at TEXT NOT NULL,
  claim_at TEXT NOT NULL,
  claim_after TEXT NOT NULL,
  dismissed_by TEXT REFERENCES users(id) ON DELETE SET NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (team_id, provider, account_key, window_ends_at, claim_at)
);
