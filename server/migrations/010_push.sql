-- Push notifications (PROTOCOL.md → Push): an iOS session registers its APNs device token, and
-- writes to a space alert the other sessions of its members. One token per session; it goes with
-- the session.
ALTER TABLE sessions
  ADD COLUMN push_token text,
  ADD COLUMN push_env text CHECK (push_env IN ('production', 'sandbox'));
CREATE INDEX sessions_push_token ON sessions (push_token) WHERE push_token IS NOT NULL;
