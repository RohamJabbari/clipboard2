# Sign in with Origin

**Origin decides who you are; a device you already use unlocks the data.**

Clipboard2 signs in only through Origin Identity (`https://id.originkit.net/identity`, client
`clipboard2`). New accounts have no password; one from before Origin keeps its password until it is
linked. Origin answers "which account is this";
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
| `no_account` | No Clipboard2 account belongs to this Origin account. The person picks a username (Origin's, suggested); the device makes `AK`, the identity key, the personal space and its device key, and signs up with the Origin token. It becomes the first trusted device, indefinitely. |
| `signed_in` | Only when the device says it kept `AK` (a session from before Origin that ended): a new device session whose token is sealed to the account's identity key. |

**Recovery.** With no signed-in device left: sign in with Origin, then recovery contacts approve
and the 72-hour wait applies, exactly as in `passwordless.md`; Origin replaces the email or
username that used to name the account.

**Linking an account from before Origin.** The two accounts become one: the Clipboard2 account's
data stays, Origin's username and verified email replace its own (unless someone else here has
them). A matching email or name never links anything: the person proves they own the Clipboard2
account, with a signed-in device or its password.

1. **On a device that's signed in:** Settings shows **Link to Origin**. `POST /v1/account/origin`
   sends the Origin token and, from a password session, a new device key. The session is the proof
   (it holds `AK`), so no password is asked.
2. **On a device that isn't:** Sign in with Origin finds no account; **Link the one I have** asks for
   the old email and password, signs in with them, and links at once. "I have a Clipboard2 password
   from before Origin" does the same without the Origin step first.
3. The password session becomes a device session. The password is retired (verifier, KDF and
   password-wrapped `AK` deleted) only when no other device is signed in with it: a Windows PC has no
   Origin sign-in yet and must not be cut off. The account's other devices link the same way.
4. A device whose password session ended keeps `AK` in its Keychain: Sign in with Origin brings it
   back with `holdsAccountKey` once the account is linked; before that it needs the password once.

**When the Origin account already has a Clipboard2 account** (say, one made by accident on a new
Mac), the server answers `origin_other_account` with its username, items and groups, and the person
picks. Origin opens one Clipboard2 account, and the server can't join two: each is encrypted with its
own keys. Keeping this device's account unties the other one; nothing in it is deleted, and a device
still signed in to it can take the link back. To bring items along, export a backup there and import it.

An operator can link existing accounts ahead of time, so a device whose session ended finds its
account on the first Origin sign-in (`server/scripts/identity-export.ts`, below).

**Deleting an account** needs a device session and the username typed.

## Decisions

| Topic | Decision |
|---|---|
| Who someone is | Origin's `sub` (stable across username changes), stored as `users.identity_sub`, unique. Never the Origin username. |
| Token check | Introspection with the client secret (`IDENTITY_CLIENT_SECRET`), never the client's word. Only a person's access token issued to Clipboard2 with write scope: API keys and read-only tokens are refused. |
| Existing accounts | Linked by their owner (above), or found through `app_user_id` (an operator's `link-user`), then remembered. |
| Origin tokens on devices | One kept, for approving Origin sign-ins (below): the sign-in of the last successful Origin step, in the Keychain (this device only), refreshed by `OriginIdentity`. A failed or cancelled step is revoked. Signing out of Clipboard2 revokes it. The Clipboard2 server never keeps an Origin token; Clipboard2's own session (opaque token, SHA-256 stored) does the rest. |
| Email | Origin's verified email, unless another account holds it. |
| Invites | None with an Origin account: anyone who has one may use Clipboard2 (decided 2026-12-26). A person blocked for this app in Origin is refused within 30 seconds, also in the sessions they already have (`403 blocked`). Sign-up without Origin (Windows) still needs a code. |
| Unlinking | Not offered: with Origin the only way in, it would only lock the account out. |
| Passwords | Only for accounts not linked yet, and until their last password device is linked. The Mac and iPhone make no new ones; the server still accepts password sign-up for Windows. |
| Profile | Origin's username and verified email, taken once, on linking. |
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
can't sign in with Origin. Its password sign-in keeps working until the account's password is
retired. What it needs, using the shared protocol and the `passwordless` test vectors:

- Origin's device flow (user code and verification address; Origin's `clients.json` must set
  `device: true` for `clipboard2`), then `POST /v1/auth/origin`.
- A P-256 device key in Credential Manager, `wrapTo`/unwrap and the number (`c2/device/v1`,
  `c2/number/v1`), polling the device request and opening `AK`.
- Device sessions: the window, its hard end and the wipe on `401`.
- Link to Origin for a Windows PC still signed in with a password (`POST /v1/account/origin` with
  its new device key), and Sign in with Origin with `holdsAccountKey` after its session ended.
- The UI for all of it, without the email and password forms.

Until then a signed-in PC keeps its account's password alive; a PC that is signed out when the last
other device is linked can't sign in again.

## Operator: linking existing accounts

Origin's `identity-link` import needs a password hash Clipboard2 never had, so accounts are linked
one by one. On the server:

```
docker exec clipboard2 node dist/scripts/identity-export.js --as <clipboard2 username or email>=<origin username>
```

prints, per account, `docker exec identity origin-identity-server link-user clipboard2 <origin username> <uid>`
for those named with `--as`, and the rest commented out (a matching name at Origin proves nothing:
confirm who it is first). `--jsonl` prints `{app_user_id, username, email}` instead. Review, then
run the lines. Linking is optional for accounts with a signed-in device: Link to Origin links them.
