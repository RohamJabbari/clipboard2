-- Push sources (PROTOCOL.md → Push): an iOS session can switch off alerts per source, "devices"
-- (its account's other devices), "groups" and "contacts". Empty: everything.
ALTER TABLE sessions
  ADD COLUMN push_off text[] NOT NULL DEFAULT '{}';
