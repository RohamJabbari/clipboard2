-- Sign in with Origin (docs/features/origin-identity.md): the Origin Identity account (`sub` from
-- introspection) a Clipboard2 account belongs to. NULL until linked; one Clipboard2 account per
-- Origin account. Origin only says who someone is: the account key still comes from a device.
ALTER TABLE users ADD COLUMN identity_sub text;
CREATE UNIQUE INDEX users_identity_sub ON users (identity_sub);

-- Device requests made after an Origin sign-in (the approver sees that Origin vouched for the person).
ALTER TABLE device_requests ADD COLUMN via_origin boolean NOT NULL DEFAULT false;
