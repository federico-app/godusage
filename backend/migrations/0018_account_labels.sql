-- The address a Mac shows for each account it sends on its own (`split`, keyed by `slot`, the
-- account's anonymous fingerprint), e.g. "dev@example.com (Dev)". Teammates see it in a member's
-- detail next to that account's spend (see stats.ts). A full upload replaces the Mac's labels; a
-- partial one only adds or changes the ones it carries. Removed with the Mac, and so with the account.
CREATE TABLE account_labels (
  user_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  provider TEXT NOT NULL,
  slot TEXT NOT NULL,
  label TEXT NOT NULL,
  PRIMARY KEY (user_id, device_id, provider, slot),
  FOREIGN KEY (user_id, device_id) REFERENCES devices(user_id, id) ON DELETE CASCADE
);
