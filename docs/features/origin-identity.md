# Sign in with Origin

**Origin decides who you are; a device you already use unlocks the data.**

Clipboard2 signs in only through Origin Identity (`https://id.originkit.net/identity`, client
`clipboard2`). There are no Clipboard2 passwords any more. Origin answers "which account is this";
the account key (`AK`), which opens everything synced, still never leaves a trusted device in the
clear and never reaches the server or Origin. Wire details: [`PROTOCOL.md`](../sync/PROTOCOL.md) →
*Sign in with Origin*; the device side builds on [`passwordless.md`](passwordless.md).

## Flows

**Sign in (Mac, iPhone).** The app opens Origin's sign-in in the system's secure browser sheet
(ASWebAuthenticationSession, PKCE S256, return address `clipboard2://auth`, through the vendored
`OriginIdentity` package in `Vendor/`). It keeps the tokens in memory only, sends the access token
once to `POST /v1/auth/origin` with a fresh P-256 device key, then revokes the Origin sign-in. The
server introspects the token with its client secret and answers:

| Answer | What happens |
|---|---|
| `pending` | The account exists. The new device shows its number; a signed-in device of the account (the card says Origin vouched for the person) picks it and wraps `AK` to the new device. As before: 5-minute requests, "This wasn't me", limits. |
| `no_account` | No Clipboard2 account belongs to this Origin account. The person enters an invite code and a username (Origin's, suggested); the device makes `AK`, the identity key, the personal space and its device key, and signs up with the Origin token. It becomes the first trusted device, indefinitely. |
| `signed_in` | Only when the device says it kept `AK` (a session from before Origin that ended): a new device session whose token is sealed to the account's identity key. |

**Recovery.** With no signed-in device left: sign in with Origin, then recovery contacts approve
and the 72-hour wait applies, exactly as in `passwordless.md`; Origin replaces the email or
username that used to name the account.

**Moving accounts from before Origin.** These had a password, from which the device derived the
key that wrapped `AK`. Every device that is still signed in holds `AK`:

1. After the update, Settings shows **Move to Origin** (Mac: Settings → Sync; iPhone: Settings).
2. **Continue with Origin** sends the Origin token and a new device key to `POST /v1/account/origin`
   from the device's existing session. The session is the proof: no password is asked.
3. The server links the Origin account (`users.identity_sub`), turns the session into a device
   session and retires the password (verifier, KDF and password-wrapped `AK` deleted).
4. The account's other password devices keep their sessions and move the same way. A device whose
   session already ended keeps `AK` in its Keychain: Continue with Origin brings it back with
   `holdsAccountKey`, no other device needed, once the account is linked.
5. A device that is signed out has no `AK`: it signs in with Origin and is approved by a moved
   device, or recovers with contacts. There is no other way in.

An operator can link existing accounts ahead of time, so a device whose session ended finds its
account on the first Origin sign-in (`server/scripts/identity-export.ts`, below).

**Deleting an account** needs a device session and the username typed.

## Decisions

| Topic | Decision |
|---|---|
| Who someone is | Origin's `sub` (stable across username changes), stored as `users.identity_sub`, unique. Never the Origin username. |
| Token check | Introspection with the client secret (`IDENTITY_CLIENT_SECRET`), never the client's word. Only a person's access token issued to Clipboard2 with write scope: API keys and read-only tokens are refused. |
| Existing accounts | Found through `app_user_id` (an operator's `link-user`), then remembered. A link to an account tied to another Origin account is refused, not moved. |
| Origin tokens on devices | One kept, for approving Origin sign-ins (below): the sign-in of the last successful Origin step, in the Keychain (this device only), refreshed by `OriginIdentity`. A failed or cancelled step is revoked. Signing out of Clipboard2 revokes it. The Clipboard2 server never keeps an Origin token; Clipboard2's own session (opaque token, SHA-256 stored) does the rest. |
| Email | Origin's verified email, unless another account holds it. |
| Invites | Sign-up stays invite-only (Origin's `open` client lets anyone reach the form, not in). |
| Unlinking | Not offered: with Origin the only way in, it would only lock the account out. |
| Passwords | Gone. The old routes answer `410 origin_required` so old app versions say "update". |
| Windows | See below. |

## Approving Origin sign-ins

Clipboard2 also answers "sign in from another device" for every Origin app (a TV, a browser on
Origin's sign-in page). While it runs (Mac: always, paused while asleep or offline; iPhone: in front)
it holds one long poll, `GET /api/device/requests/next?wait=25`, with the kept Origin token; errors
back off from 2 s to 5 minutes. A request shows a prompt ("“device” wants to sign in to app") and is
marked seen at once (`POST …/{id}/seen`, else Origin moves it on after 15 s). Touch ID / Face ID / the
passcode comes first, then the three numbers (keys 1 to 3; Esc or Deny says no without
authenticating, Deny has the focus). `POST …/{id}/answer` once; a wrong pick reads "Denied: that was
not the number on the other device". Expiry or a `404` closes the prompt; `401` after a refresh or
`403` turns approvals off until the next Origin sign-in. The Mac also posts a notification that opens
the prompt. Settings (Mac: Sync; iPhone: Settings) shows Origin Sign-in Requests, with Turn On for
devices signed in before this (one more Origin sign-in) and Turn Off. Code: `OriginApprovals.swift`,
`OriginApprovalView.swift`, `OriginApprovalWindow.swift` (Mac). Windows has no Origin sign-in yet, so
no approvals either.

## Threat model

Adds to the one in `passwordless.md`.

| Threat | Defence | Residual risk |
|---|---|---|
| Origin compromised, or someone has the person's Origin password | Origin never holds `AK` or any key. An Origin sign-in only creates a device request that a signed-in device must approve with number matching, or starts a recovery that contacts approve with a 72-hour wait every device sees. | A person who approves a request they didn't start. The card says Origin vouched for the person, which is no proof it was them. |
| A forged or stolen Origin token | Introspection: the token must be live, issued to Clipboard2, a person's (not an API key) with write scope. Limits per token, IP, account and device key; pauses and blocks as for device requests. | A token stolen within its hour can ask for approval, as above. |
| `holdsAccountKey` claimed falsely | The session token is sealed to the account's identity key: useless without `AK`. | Such an attempt leaves an unusable session in the device list until revoked (rate-limited). |
| An operator links the wrong Origin account | Linking only finds the account; the key still comes from the account's devices or contacts. `link-user` needs root on the server. | Requests from the wrong person reach the account's devices, like any stranger's. |
| Lost Origin account | Origin's own recovery (admin reset link). Clipboard2's data stays encrypted meanwhile. | Without Origin, no new device can ask to join; signed-in devices keep working. |
| Malicious server | As before: it never sees `AK`; number matching catches a swapped device key. It could link an account to another `sub`, which only lets that person ask for approval. | |

## Windows

Windows only ever had password accounts and has no device key, approval or recovery code yet, so it
can't sign in with Origin. Its password sign-in no longer works (the server answers
`410 origin_required`). What it needs, using the shared protocol and the `passwordless` test vectors:

- Origin's device flow (user code and verification address; Origin's `clients.json` must set
  `device: true` for `clipboard2`), then `POST /v1/auth/origin`.
- A P-256 device key in Credential Manager, `wrapTo`/unwrap and the number (`c2/device/v1`,
  `c2/number/v1`), polling the device request and opening `AK`.
- Device sessions: the window, its hard end and the wipe on `401`.
- Move to Origin for a Windows PC still signed in with a password (`POST /v1/account/origin` with
  its new device key), and Continue with Origin with `holdsAccountKey` after its session ended.
- The UI for all of it, without the email and password forms.

Until then a Windows PC still signed in with a password keeps syncing until its session ends.

## Operator: linking existing accounts

Origin's `identity-link` import needs a password hash Clipboard2 never had, so accounts are linked
one by one. On the server:

```
docker exec clipboard2 node dist/scripts/identity-export.js --as <clipboard2 username or email>=<origin username>
```

prints, per account, `docker exec identity origin-identity-server link-user clipboard2 <origin username> <uid>`
for those named with `--as`, and the rest commented out (a matching name at Origin proves nothing:
confirm who it is first). `--jsonl` prints `{app_user_id, username, email}` instead. Review, then
run the lines. Linking is optional for accounts with a signed-in device: Move to Origin links them.
