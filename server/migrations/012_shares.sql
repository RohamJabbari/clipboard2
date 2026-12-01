-- Share links (docs/features/sharing.md → Share links): one item sealed on the sender's device with
-- a key that only the link carries. The server keeps the ciphertext until the share expires or (one
-- time) is opened, and the row itself until 7 days after expiry, so the page can still say
-- "expired" or "already opened". Deleting the account deletes its shares.
CREATE TABLE shares (
  id          text PRIMARY KEY,              -- 16 random bytes, base64url (22 chars)
  owner_uid   text NOT NULL REFERENCES users (uid) ON DELETE CASCADE,
  kind        text NOT NULL CHECK (kind IN ('text', 'file')),
  ciphertext  bytea,                         -- NULL once expired or opened
  size        integer NOT NULL,              -- of the ciphertext, for the per-user quota
  one_time    boolean NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL,
  opened_at   timestamptz                    -- one-time shares only
);

-- The quota counts a user's live shares; the sweep walks by expiry.
CREATE INDEX shares_owner_live ON shares (owner_uid) WHERE ciphertext IS NOT NULL;
CREATE INDEX shares_expires ON shares (expires_at);
