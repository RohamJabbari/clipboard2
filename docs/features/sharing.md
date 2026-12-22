# Share links and Wi-Fi (1.14)

Send one item to someone who doesn't use Clipboard2: a password, a secret, a Wi-Fi network, or any
copied text or image. The device encrypts it with a fresh key, uploads only the ciphertext, and
shows a link and its QR code. The key travels in the link's fragment (`#…`), which browsers never
send to a server, so the server stores something it can't read. The page at the link decrypts it in
the browser.

## In the apps

- **Wi-Fi networks in Auth** (Mac and iOS): New → Wi-Fi Network. Network name (SSID), password,
  security (WPA/WPA2/WPA3, WEP, none) and "Hidden network". They are listed under **Wi-Fi** in Auth.
  The detail shows the standard join QR code (`WIFI:…`, below), which a phone camera scans to join,
  and **Share Link**.
- **Share Link** on a password, a secret or a Wi-Fi network (Auth), and **Share as QR** on a copied
  text or image (Copies and Saved): the link, its QR code, Copy and Send (the share sheet on iOS,
  the sharing picker on the Mac).
  - Auth items are **one-time** by default; copies aren't. A toggle changes it before the link is made.
  - Links expire after **24 hours** (1 hour, 24 hours or 7 days to choose).
- **Auth lock:** opening Auth asks for Face ID / Touch ID / the device password once; showing
  and copying inside it ask nothing more. Making a share link of a password, secret or Wi-Fi network
  always asks again, even inside Auth: the link hands the value to someone else. Leaving the tab (another chip on the Mac, another
  tab on iOS), closing the panel (unless "Leave Unlocked For…" is running) or sending the app to the
  background locks it again.
- **Windows:** secrets live in Saved, so Wi-Fi networks do too: **New Wi-Fi…** in Saved's bar (into the
  open folder), the network and its security in the details, and Ctrl+K → **Show QR Code** / **Edit Network…**
  (Windows Hello like Show). Ctrl+K → **Share Link…** on a secret, password or network asks Windows Hello every
  time, even while secrets are unlocked; **Share as QR…** on copied text or an image asks nothing. The pane:
  Space one-time, ←/→ expiry, Enter makes the link, then Enter (or Ctrl+C) copies it. A secret's link is copied
  like a secret (kept out of clipboard history, cleared after 30 s). Copy only: there's no Send (share sheet) yet.
- **iOS Join:** not offered. `NEHotspotConfiguration` needs the Hotspot Configuration entitlement
  (a provisioning profile change); the QR code joins from any other phone's camera instead.

## Wi-Fi entries

A Wi-Fi network is a `secret` item (PROTOCOL.md → Item payloads) whose `value` is the password, with
one extra field:

```jsonc
{"v":1,"type":"secret","name":"Home","value":"<password>","createdAt":0,
 "wifi":{"ssid":"Home Network","security":"WPA2","hidden":true}}
```

- `wifi.ssid`: the network name, as typed (not trimmed inside; may differ from `name`, the label).
- `wifi.security`: `WPA`, `WPA2`, `WPA3`, `WEP` or `none`. Unknown values read as `WPA2`.
- `wifi.hidden`: omitted when false.
- With `security: "none"` the value is empty.
- Old clients see a plain secret (name and password) and ignore `wifi`; one that rewrites the item
  (an edit on Mac ≤ 1.13, iOS ≤ 1.13) drops it, and the entry becomes a plain secret.
- Mac: the Keychain item's description JSON (`SecretExtras`) carries `wifi`, like a password's
  username and sites.

### Join QR code

```
WIFI:T:<type>;S:<ssid>;P:<password>;H:true;;
```

- `T`: `WPA` for WPA, WPA2 and WPA3; `WEP` for WEP; `nopass` for none (then `P` is left out).
- `H:true` only for hidden networks.
- In `S` and `P`, each of `\ ; , : "` is escaped with a backslash.

`Core/Sharing/WiFiQR.swift` builds it; vectors are in `docs/sync/test-vectors.json` → `share.wifi`.

## Share links

### Cryptography

```
key     = random(32)
sealed  = AEAD(key, plaintext, "c2/share/v1/" + kind)          kind: "text" | "file"
link    = <API base> + "/s/" + id + "#k=" + base64url(key) [+ "&o=1"]
```

- `AEAD` is the protocol's AES-256-GCM: `0x01 ‖ nonce(12) ‖ ciphertext ‖ tag(16)`.
- `base64url` is RFC 4648 §5 without padding (43 characters for the key).
- `o=1` marks a one-time link, so the page asks before opening it (link previews and mail scanners
  that run scripts would otherwise use it up). It is a hint for the page only; the server enforces
  one-time on its own.
- `id` comes from the server (22 base64url characters, 128 random bits).
- The API base on origin is `https://origin.tail9bf9d6.ts.net/clipboard2`, so links look like
  `https://origin.tail9bf9d6.ts.net/clipboard2/s/<id>#k=<key>`.

**Plaintext:**

- `text`: `utf8(header JSON)`.
- `file`: `utf8(header JSON) ‖ 0x00 ‖ file bytes`. JSON never contains a raw `0x00`, so the first
  zero byte ends the header.

**Header JSON** (readers ignore unknown fields; writers omit empty ones):

```jsonc
{"v":1,"type":"text","text":"…"}
{"v":1,"type":"secret","name":"…","value":"…"}
{"v":1,"type":"password","name":"…","username":"…","password":"…","urls":["…"],"notes":"…"}
{"v":1,"type":"wifi","name":"…","ssid":"…","password":"…","security":"WPA2","hidden":true,
 "qr":"<base64 PNG of the join QR code, one pixel per module, with its quiet zone>"}
// kind "file" only:
{"v":1,"type":"image","name":"Photo.png","mime":"image/png","size":0}
{"v":1,"type":"file","name":"Report.pdf","mime":"application/pdf","size":0}
```

The Wi-Fi QR is drawn by the sending device and carried in the payload, so the page needs no QR
encoder of its own. Vectors: `docs/sync/test-vectors.json` → `share` (fixed key and nonce; the
page's decryption and both apps' encryption are tested against it).

### API

| Request | Response |
|---|---|
| `POST /v1/shares` `{kind: "text", ciphertext, expiresIn?, oneTime?}` | `201 {id, expiresAt}`. `ciphertext` (base64) of at most 64 KiB of plaintext (plus the 29 bytes AEAD adds). |
| `POST /v1/shares/file?expiresIn=<ms>&oneTime=1` body: the sealed bytes, `Content-Type: application/octet-stream` | `201 {id, expiresAt}`. At most 10 MiB plus the AEAD overhead. |
| `GET /v1/shares/:id` | **No session.** `200`, body: the sealed bytes (`application/octet-stream`), headers `X-Share-Kind: text\|file`, `X-Share-One-Time: 1\|0`, `X-Share-Expires-At: <ms>`. A one-time share's ciphertext is deleted in the same transaction. `410 {error: "opened"}` for a one-time share opened before, `410 {error: "expired"}` past its expiry, `404 not_found` for unknown or purged ids, `429 rate_limited`. |
| `GET /s/:id` | The share page (HTML). `GET /s/share.css`, `/s/share.js`, `/s/share-crypto.js`: its assets. |

- `expiresIn`: milliseconds, default 24 hours, at least 1 minute, at most 7 days (`400 invalid` outside).
- `oneTime`: default `true`.
- **Limits:** 100 live shares and 50 000 000 bytes of live share ciphertext per user (`403 quota_exceeded`),
  64 KiB text and 10 MiB files (`413 too_large`); opening: 30 per minute per IP (`429`); creating
  counts against the usual per-device request limit.
- **Lifetime:** a share's ciphertext is dropped when it expires or (one-time) when opened; the row
  (id, owner, times) stays until 7 days after its expiry so the page can say "expired" or "already
  opened", then is purged. The server sweeps opportunistically, at most every 10 minutes per
  instance. Deleting an account deletes its shares.
- **Storage:** the ciphertext is kept in Postgres (`shares`, migration 012), files included, so
  share links need neither Cloud Storage nor the self-hosted disk storage, and the page only ever
  talks to its own origin. `HEAD` is not answered, so nothing but a `GET` can use up a one-time link.
- **What the server sees:** the owner, kind (`text` or `file`, not what the item is), size, times
  and whether it was opened. Never the key or the content.

### The page

`server/public/share.html` with `share.css`, `share.js` and `share-crypto.js`: no framework, no
external requests, served with

```
Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self';
  img-src 'self' blob: data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'
Referrer-Policy: no-referrer
Cache-Control: no-store
X-Content-Type-Options: nosniff
X-Robots-Tag: noindex
```

- Every URL in it is relative (`share.css`, `../v1/shares/<id>`), so it works under the gateway's
  `/clipboard2` prefix as well as at the server's root.
- It reads the key from the fragment and never sends it anywhere. A one-time link (`o=1`) waits for
  a tap on **Open** before fetching, and removes the fragment from the address bar once opened.
- States: loading, the item, expired, already opened, not found, decryption failed (a damaged or
  incomplete link), rate limited, offline.
- Items: text (Copy, Share), secret (Copy), password (username and password with Copy each, sites,
  notes), Wi-Fi (network name, Copy password, the join QR code), image (the image, Save, Share),
  file (name and size, Save). Share uses the Web Share API where the browser has it.
- Light and dark follow `prefers-color-scheme`; the layout is phone-first with large text.
