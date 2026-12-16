# Auth, autofill and email codes (Mac, 1.11+)

Mac only. Windows later (it needs a browser extension: there's no system autofill to plug into).

Build in phases; each phase ships on its own:
1. The Auth chip and passwords
2. Filling by hand
3. System autofill
4. Email codes

## Phase 1: the Auth chip and passwords

### What Auth lists
- **Passwords** (new): a site or app, a username and a password. It's a secret with two new fields.
- **Secrets:** as today. A secret can be given a site, which turns it into a password with an empty username.
- **Authenticators:** owned and shared, as today. They're no longer listed in Saved.
- **Email codes:** phase 4.
- **Personal info cards:** phase 2.

### Touch ID (1.13.x)
`SecretAccess` (Clipboard2/Services/SecretAccess.swift) decides when secrets ask:
- **Opening Auth** (the chip) asks once. The panel never opens on Auth: left there, it opens on Copies. Until it's answered the list
  shows only "Auth Is Locked" with Unlock; cancelling keeps it locked. While Auth stays open,
  showing and copying passwords, secrets and codes ask nothing more. Leaving it (another chip, or
  closing the panel) locks it; coming back asks again.
- **Shortcut pastes** (slot shortcuts, the panel's Return and ⌘C on a secret, filling a password,
  the services menu) ask at most every 10 minutes: after one was allowed, the next ones paste
  without asking until 10 minutes have passed.
- Everything else (editing, sharing, sending) keeps the unlock window from Settings. Leave Unlocked
  For… covers all of it; sleep, screen lock and Lock Now end Auth and the shortcut window.

The iPhone does the same for its Auth tab (docs/features/ios.md → Auth lock).

### Sources
- Everything is grouped by **source**: the registrable domain (`accounts.google.com` and `mail.google.com` → `google.com`). Use the public suffix list, bundled.
- A source row shows its icon (the site's favicon, fetched once and cached; otherwise its first letter) and name, with its items beneath:
  - passwords: username
  - authenticator: live code
  - secrets: name
  - email codes: code + age
- Matching items to a source:
  - **Passwords:** their sites (a password can have several sites, e.g. `google.com`, `youtube.com`).
  - **Authenticators:** the `issuer`, mapped to a domain. A bundled table covers the ~200 common issuers ("Google" → google.com, "GitHub" → github.com). Otherwise, a site the user sets on the authenticator (Edit → Website).
  - **Secrets with no site:** a "No website" group at the end.
- Sorted by most recently used source first, then by name. Search matches source name, site, username, item name and issuer. Never values.
- Selecting an item:
  - The preview shows its fields masked: username, password, site(s), code.
  - Each field has its own Copy button and Fill button. Revealing or copying a password asks for Touch ID, like secrets.
  - Return fills (phase 2) or, until phase 2 ships, pastes the password.

### New and edited passwords
- Auth's header has **+** → New Password… / New Secret… / New Authenticator….
  - The form fields: site(s), username, password (with Generate), notes.
- **Generate:** offers two passwords side by side, both 20 characters; the user picks one and nothing is filled before that.
  - **Letters & digits:** Apple's style, `xxxxxx-xxxxxx-xxxxxx`, with one uppercase, one lowercase and one digit guaranteed.
  - **With symbols:** no hyphens, at least one uppercase, lowercase, digit and symbol. Symbols are `!#$%&*+.=?@^_~` only: no quotes, backslash, backtick or space, which commonly break sites and shells.
  - The same two options appear wherever a strong password is suggested (Suggest Strong Password, phase 2).
- Import: CSV from Apple Passwords, Chrome or 1Password export (`url,username,password,notes`). Settings → Auth → Import…. The file is read once and never kept. Replaced by the guided import with a review list (see "Guided import").

### Sync and storage
- The secret payload gets `username` (string, optional) and `urls` (string array, optional), and the authenticator payload gets `urls`. Document both in `docs/sync/PROTOCOL.md`.
  - Both are part of the fingerprint.
  - Unknown-field rules: older clients must keep fields they don't know when they rewrite a payload. Check the Windows client before shipping: if it drops them, a Windows edit would wipe `username` and `urls`. In that case, ship Windows 1.10.x preserving unknown fields first.
- Storage moves from the login Keychain to the **data protection Keychain** in a shared access group, `XWTH2647FF.at.softmaze.Clippy.shared`, so the autofill extension (phase 3) can read it.
  - **Done in phase 3, AutoFill builds only** (`CLIPBOARD2_AUTOFILL=1`, docs/features/autofill-setup.md). Other builds keep the login Keychain (username and sites in the item's description, notes in a second item). A moved secret keeps its creation date in the description (`created`), since the new item gets a new one and the creation date syncs.
  - Migrate once at launch: copy, verify, then delete the old items.
  - Keep reading the old location if the copy failed.
- Member access is unchanged: groups without Secrets access never see passwords either.

## Phase 2: filling by hand
- **Fill:** from Auth, Return on an item fills the target app's focused field.
  - On a password: if the focused field is a text field and the next field is a secure field, type the username, Tab, then the password. If the focused field is secure, only the password.
  - On an authenticator or email code: the code.
  - Typing uses synthetic key events, not the clipboard, so nothing lands in history.
  - If the target can't take typed input (secure input elsewhere), fall back to a transient paste that is never stored.
- **Suggested for this site:**
  - When the panel opens over a browser, read the page URL: Safari and Chromium browsers expose it through Accessibility (`AXURL` / the address field). Firefox: the window title only, best effort.
  - Auth then shows a top section, "For ‹site›", with that source's items.
  - If nothing matches, the full list shows. The user picks manually, and Fill offers "Remember for ‹site›", which adds the site to that password.
- **The paste icon in text fields** now appears in password fields too. There it lists only Auth items, filtered to the page's site, with **Suggest Strong Password** at the end.
  - Suggest Strong Password:
    - generates a password and fills it
    - fills a second password field on the page as well, if there is one (confirm field)
    - saves a new password for the site, taking the username from the nearest text field above
    - shows a notice: "Saved a password for ‹site›" with Undo
- **Personal info cards** (in Auth, under "Me"): name, email, phone, company, street, postcode, city and country.
  - Several cards are allowed (Work, Home).
  - In a text field, the paste icon guesses the field from its accessibility label, placeholder or identifier (email, name, phone, street, zip, city, country) and offers the matching value first.
  - **Fill Form** fills every field it can recognise in the same web area.
  - The rest of the card's values follow, so anything can be picked manually.
  - **Storage: local only in this phase.** Cards are one item in the login Keychain on this Mac. They are not a sync payload and don't sync between devices or to groups.

### As built (1.11)
- **Fill:** Return on a password fills it (⌘K → Fill, and Fill in the preview). A plain secret (no site, no username) still pastes, concealed, as before: it may be multi-line. In a text field with no password field after it, Fill types only the username (username-first sign-ins), or the password when there's no username.
  - The focused field's kind comes from `AXSubrole` `AXSecureTextField`; the next field from VoiceOver's text-field search in the web area (`AXUIElementsForSearchPredicate`), else a bounded tree walk.
  - "Secure input elsewhere" is `kCGSSessionSecureInputPID` naming a process other than the target. The target's own password field holding secure input doesn't block typing.
  - Without Accessibility, the value lands on the clipboard (concealed, transient) for a manual ⌘V.
- **Remember for ‹site›:** the preview of a password that isn't for the page shows **Fill and Remember for ‹site›**. No prompt after filling.
- **Paste icon:** in a password field it lists the page's passwords (all passwords outside browsers) and the page's authenticators, then Suggest Strong Password with the two options above. In a text field on a page with passwords for its site, an **Auth** chip offers them too (username, Tab, password).
  - Suggest Strong Password types the chosen password, then the next password field after it (confirm), saves it named after the site with the nearest text field above as username, and shows "Saved a password for ‹site›" · Undo. Undo deletes the saved password; what was typed stays in the page.
- **Me:** cards are listed at the end of Auth; + → New Card…; double-click or Edit… edits inline in the right pane. With cards, the paste icon gets a **Me** chip; it opens on Me when the field's kind is recognised and a card has that value. Fill Form fills only empty fields.

## Phase 3: system autofill (passwords and codes)
- An AutoFill **credential provider extension**, "Clipboard2", provides **passwords** and **one-time codes** (macOS 15+). Clipboard2 then appears in the system autofill suggestions in Safari, Chrome and apps, next to or instead of Apple Passwords.
- Register credential identities with `ASCredentialIdentityStore`:
  - every password (site + username)
  - authenticators and email codes as one-time code identities for their source's domain
  - Update them on every change and on sync.
- Filling from the system UI asks for Touch ID inside the extension, unless the app's unlock window is still open.
- Settings → Auth shows whether Clipboard2 is enabled as an autofill provider. If it isn't, it gives one line and **Open AutoFill Settings** (System Settings → General → AutoFill & Passwords). No dialogs.
- **Checked:** Developer ID supports the AutoFill Credential Provider, Keychain Sharing and App Groups capabilities, with Developer ID provisioning profiles. Until those exist, builds leave AutoFill out (docs/features/autofill-setup.md).
- How it's built:
  - Target "Clipboard2 AutoFill" (`at.softmaze.Clippy.autofill`), embedded only with `CLIPBOARD2_AUTOFILL=1`. It compiles `Clipboard2/Shared/` and `TOTP.swift` with the app.
  - The app writes an index to the shared Keychain (titles, usernames, registrable domains; never values). The extension matches a site by host suffix against those domains, and reads values only after Touch ID.
  - The unlock window is shared as an end time in the shared Keychain. It only counts while the app runs, and is never trusted beyond a week.
  - Email codes (phase 4) are handed over with `AutoFillIdentities.update(codes:)`, which does nothing without AutoFill.

## Phase 4: email codes
- Settings → Auth → **Email accounts** → Add:
  - **Microsoft** (Outlook, Hotmail, Microsoft 365): OAuth 2 with PKCE in the browser, Graph `Mail.Read`. App registration is free (the owner registers it; the client id is in the build config).
  - **Google** (Gmail): OAuth 2 with PKCE, `gmail.readonly`.
    - The app stays **unverified**: up to 100 users, each sees Google's warning once.
    - The client id is in the build config. The publishing status must be "In production", or tokens expire after 7 days.
  - **Other (IMAP):** email address and app password. The server is guessed from the domain, with presets for Gmail, Yahoo, iCloud, GMX, web.de, AOL and Outlook.com via OAuth only. A server field is available behind "Advanced".
    - The help text says how to make an app password for the chosen provider.
- Several accounts are allowed. Tokens and passwords go in the Keychain.
- **Fetching:**
  - Only new messages from the last 10 minutes, in the inbox (and Gmail's Updates category).
  - Microsoft and Gmail: every 5 s; every 2 s while the panel is open or a one-time-code field is focused. IMAP: IDLE, else every 30 s (5 s when urgent).
  - The panel being open, or focusing a code field, fetches immediately.
- **What's kept:** only the code, the sender's domain, the account and the time. Never the message body or subject.
  - Codes are kept in memory and in the Keychain for 10 minutes, then deleted.
  - Nothing is synced or sent to the Clipboard2 server.
- **Recognising a code:**
  - The subject and plain-text body are scanned, on device.
  - A 4–8 digit or 6–8 character alphanumeric token near a keyword: code, verification, verify, one-time, OTP, PIN, passcode, security code, Bestätigungscode, Sicherheitscode, Code, Einmalcode, TAN.
  - Exclude amounts, dates, years, phone numbers and order numbers. If there are several candidates, take the one closest to a keyword.
  - Unit tests cover a corpus of ~40 real-shaped samples (Google, Microsoft, Apple, Amazon, banks, German services).
- **Where codes show:**
  - At the top of Auth for 10 minutes, under their source ("Google · 2 min ago").
  - As a one-time code in system autofill (phase 3) and in Fill.
  - A notification "Code from ‹Source›". It never contains the code unless the user turns on "Show codes in notifications".
- **Matching the sender to a source:** the sender's domain (e.g. `accounts.google.com` → google.com, `no-reply@microsoft.com` → microsoft.com).

### As built (1.11)
- Code: `Clipboard2/Services/Email/` (extractor, MIME, IMAP client and parser, OAuth, sources, `EmailCodeCenter`), `UI/Panel/EmailCodeViews.swift`, `UI/Settings/EmailAccountsSection.swift`. Tests: `Clipboard2Tests/EmailCodesTests.swift` (41-sample corpus).
- **Client ids** live in `Clipboard2/Resources/OAuthClients.plist` (`MicrosoftClientID`, `GoogleClientID`, `GoogleClientSecret`). It ships empty: an empty id hides that provider's Add button; IMAP is always offered.
- **Sign-in:** `ASWebAuthenticationSession` (ephemeral, so no "wants to sign in" alert) with a **loopback redirect** for both providers. The app listens on the loopback interface at a random port for that one request, then closes the sheet.
  - Microsoft: authority `common`, redirect `http://localhost:<port>`, scopes `openid email offline_access https://graph.microsoft.com/Mail.Read`. Public client, no secret.
  - Google: redirect `http://127.0.0.1:<port>`, scopes `openid email https://www.googleapis.com/auth/gmail.readonly`, `access_type=offline`, `prompt=consent`. Desktop client; its "secret" is sent as Google requires (it isn't secret).
  - The account's address comes from the id_token. Adding the same address again replaces its tokens (that's also how to reconnect after "Signed out").
- **Fetching** (decided):
  - Microsoft: `GET /me/mailFolders/inbox/messages?$filter=receivedDateTime ge <now−10 min>` with `Prefer: outlook.body-content-type="text"`. Not delta: the filter is stateless and returns only the window. After the first look the window starts 2 minutes before the newest message seen, so polling doesn't download the same bodies again and again.
  - Gmail: `messages.list q="after:<epoch> {in:inbox category:updates}"`, then each new id as `format=raw` (parsed by our MIME code). Not `history.list` (needs a stored history id; `newer_than:` only knows days).
  - IMAP: TLS on 993 (plain only if TLS is turned off under Advanced; no STARTTLS). LOGIN, EXAMINE INBOX (read-only), `UID SEARCH` (since yesterday the first time, then `UID n:*`), dates first via `UID FETCH (UID INTERNALDATE)`, then header fields + the first 32 KB of `BODY.PEEK[TEXT]` for the recent ones. IDLE (renewed every 9 min) when offered, else every 30 s.
  - **Cadence:** Microsoft and Gmail every 5 s, every 2 s while *urgent*: the quick panel is open, or the frontmost app's focused field looks like it wants a one-time code (for at most 5 minutes per focus). `autocomplete="one-time-code"`, `inputmode` and `maxlength` aren't visible through Accessibility, so a code field is guessed from its label, placeholder or identifier (code, OTP, verification, Bestätigungscode, Sicherheitscode, 2FA, TAN…, but not ZIP, promo or voucher codes) or from a row of 4–8 equally narrow boxes (one digit each). The guess runs in the text field watcher while an email account exists and Accessibility is allowed.
  - **Request rate:** a Microsoft look is one request (≤ 12/min, ≤ 30/min urgent, per account); Graph allows 10 000 per 10 minutes per mailbox. A Gmail look is one `messages.list` plus one `messages.get` per new message, 5 quota units each (≤ 60 units/min, ≤ 150 urgent); Gmail allows 15 000 units per minute per user. IMAP IDLE costs nothing between messages.
  - Opening the panel and waking the Mac look at once. Errors back off ×2 per failure (from 10 s) up to 15 min, and at least a minute after a 429; a revoked sign-in waits 6 h (or until re-added). No accounts: no loops.
- **Kept:** code, sender's registrable domain, account id, time, in memory and one Keychain item (`<bundle id>.email`, account `codes`), dropped after 10 minutes. Accounts and credentials sit in the same small vault type (`EmailVault`) so phase 3 can move it to the shared Keychain.
- **Recognising:** URLs and addresses are removed first. Candidates: 4–8 digits, 3+3/4+4 digits split by a space or hyphen, or 6–8 capitals and digits with a digit (also `ABC-123`). Keywords additionally include confirm*, authenti*, Verifizierung*, Anmeldecode and any *code word; promo/QR/post/gift codes are negative keywords. Excluded: years 1900–2099, parts of dates/times/amounts/longer numbers, phone/IBAN groups, numbers after order/invoice/customer-number/tracking/phone words or `#`/`+`, numbers next to currencies or units, and anything near promotion words. Score = distance to the nearest keyword (a keyword after the code costs a little more, a code alone on its line a little less).
- **Shows:** Auth gets an "Email codes" section on top and the same code again as the first row of its source when that source is listed. Return pastes (transient, cleared after 30 s, never in history); the context menu also copies. Search matches the source.
- **Notifications:** "Code from ‹domain›", body "Open Auth to paste it" (or the code with Settings → Auth → Email accounts → "Show codes in notifications"); "Notify when a code arrives" turns them off. They follow the system permission and Focus, not the Sync notification switches. Clicking opens Auth with the code selected.
- **AutoFill hook:** `EmailCodeCenter.codesChanged()` has the one TODO to call `AutoFillIdentities.update(codes:)` once phase 3 lands.

### What the owner registers
- **Microsoft (Azure portal → Microsoft Entra ID → App registrations → New registration):**
  - Supported account types: "Accounts in any organizational directory and personal Microsoft accounts".
  - Platform: **Mobile and desktop applications**, redirect URI `http://localhost` (any port is accepted for localhost).
  - API permissions: Microsoft Graph, delegated: `Mail.Read`, `offline_access`, `openid`, `email` (no admin consent needed for personal accounts; some work tenants require it).
  - No client secret. Copy the Application (client) ID into `MicrosoftClientID`.
- **Google (Google Cloud console):**
  - Enable the **Gmail API**.
  - OAuth consent screen: External; app name, support email, developer contact; scopes `openid`, `.../auth/userinfo.email`, `https://www.googleapis.com/auth/gmail.readonly` (restricted).
  - Publishing status **In production** (Testing expires refresh tokens after 7 days). Don't submit for verification: unverified, up to 100 users, each sees Google's warning once.
  - Credentials → Create OAuth client ID → **Desktop app**. Nothing to register for the redirect (loopback `http://127.0.0.1:<port>` is allowed for desktop clients). Copy Client ID and Client secret into `GoogleClientID` / `GoogleClientSecret`.

## Saving logins (1.13)
- Clipboard2 offers to save a login when it knows the password:
  - it filled or generated it (Fill, Suggest Strong Password). Those are saved already, so no offer.
  - the user **pasted** it into a password field (`AXSecureTextField`), with ⌘V or Clipboard2's paste. The value is read from the pasteboard at paste time, never from Accessibility.
- When the login is submitted, and no saved password for that site and username has the same value, a toast (never a dialog) asks:
  - **"Save password for ‹site›?"**, with the username: Save · Not now · Never for this site.
  - **"Update password for ‹site›?"** when a password for that site and username has another value: Update · Not now.
  - It goes after 20 s. Saving needs no Touch ID.
- Submitted means: Return in the form, the password field losing focus to a button or the page, or the page URL / window title changing within ~10 s.
- The username is the nearest text field above the password field (its AX value).
- Site: the page's domain in browsers; in apps, the app (bundle id, named after the app) when there's no URL.
- The captured value is kept only while the toast lives, then zeroed.
- Settings → Auth → **Saving passwords**: "Offer to save passwords" (on by default) and the "Never" sites, each with a remove button.

### As built (1.13)
- Code: `Services/LoginSaving.swift` (pure: `LoginSite`, `SensitiveValue`, `SaveOfferPolicy`, `SubmitDetector`, `LoginSaveCoordinator`), `Services/LoginSaveWatcher.swift` (Accessibility, pasteboard, toast), `UI/Settings/PasswordImportSettings.swift` (`SavingPasswordsSection`). `ActionToast` takes several buttons, a detail line and an `onDismiss`. Tests: `Clipboard2Tests/LoginSavingTests.swift`.
- **Seeing a paste.** A password field turns on Secure Event Input, which hides key presses from every other app, so the user's ⌘V can't be seen as a key there. Instead:
  - Clipboard2's own paste calls `PasteService.willPostPaste` right before it sends ⌘V; if the focused element is a password field, the pasteboard text is captured. Exact.
  - Any other paste: while a password field is focused, `AXValueChanged` is observed on that field. Only its **length** is read (`AXNumberOfCharacters`, else the length of the bullets browsers report as its value). A paste is a change that grows the field by exactly the clipboard text's length in one step, or replaces it with a text that long (`PasteGuess`; single-line, 4–256 characters). Then the pasteboard text is captured.
  - A global ⌘V key monitor covers fields without Secure Event Input.
  - If the field's length later stops fitting the captured value (typed into after the paste), the capture is dropped.
- **Submit** (`SubmitDetector`): Return (global key monitor, so only where keys are visible); focus leaving the field for a button, link or the page (checked on the text field watcher's focus change and 350 ms after any click); not when it moves to another text field (a confirm field) or another app. While a capture is pending, the front window's title + `AXDocument` is polled every second; a change within 10 s of the field last being used counts.
- **Decision** (`SaveOfferPolicy`, in order): turned off → nothing; filled/generated → nothing; "Never" site → nothing; any of the site's passwords holds the value → nothing; one with the same username (case-insensitive) → Update; no username known and the site has exactly one password → Update that one; the value is a saved secret's (pasted from Auth) → nothing; else Save.
- Saved passwords match the site by domain (`SiteMatch`); for an app, a password with no sites named after the app. Save names the password after the site (or app) with the site as its only URL (apps: none).
- **The value:** `SensitiveValue` keeps the only long-lived copy as bytes, overwritten with zeros when the offer is answered or times out, when another paste replaces it, when the field is typed into, and when nothing is submitted within 2 minutes. Swift strings made from it to compare or save are short-lived copies.
- Password managers on the ignored-apps list, and Clipboard2 itself, are never watched. A browser page whose address can't be read gets no offer.
- The text field watcher now runs when either the paste icon or "Offer to save passwords" is on.

## Guided import (1.13)
- Settings → Auth → **Import**: buttons for **Apple Passwords / Safari**, **Chrome** (and Arc, Brave, Edge), **Firefox**, **1Password**, **Bitwarden** and **Other CSV**.
- Each shows its export steps in a line or two and an **Open** button for the right app or page:
  - Passwords app: File → Export All Passwords… (macOS 14: Safari → File → Export → Passwords…)
  - Chrome: chrome://password-manager/settings → Export passwords
  - Firefox: about:logins → ⋯ → Export Logins…
  - 1Password: File → Export → CSV
  - Bitwarden: File → Export vault → .csv
- Then it watches ~/Downloads and the Desktop for a new matching CSV for 10 minutes. The file can also be dropped on the section or picked with **Choose File…** (the system file chooser, the only window it opens).
- Nothing is imported straight away. The export's entries show in a **review list**, inline (no dialog):
  - each entry: site, username, the password masked (never revealed) and a status tag: **New**, **Duplicate** (same site, username and password saved already), **Changed** (same site and username, another password) or **Authenticator**
  - a checkbox each: New, Changed and Authenticator checked; Duplicates unchecked and greyed
  - above: a search field, **Select all / none**, a filter (All / New / Changed / Duplicates)
  - below: **Import N** and **Cancel**
- Only checked entries are imported; Changed ones update the saved password.
- After Import or Cancel the CSV is moved to the **Trash**, with a line saying so and **Undo** (puts it back). The one-line result shows above it.
- The parsed values are dropped from memory when the review closes.

### As built (1.13)
- Code: `Services/PasswordExportImport.swift` (`PasswordExportSource` with steps and file-name patterns, `ExportOpener`, `ExportFileMatcher`, `FolderChangeWatcher`, `FileTrashing`, `PasswordImportCenter`), `Services/PasswordImportReview.swift`, `UI/Settings/PasswordImportSettings.swift`. Tests: `Clipboard2Tests/GuidedImportTests.swift`.
- **Watching:** a `DispatchSource` file-system source (write/rename/link) on each folder; a change is looked at 0.7 s later, when a download has settled. A file counts when it's a non-empty `.csv`, created at most 5 s before watching started, and its name fits the source: `Passwords*.csv` (Apple), `*Passwords*.csv` (Chromium: "Chrome Passwords.csv", "Microsoft Edge Passwords.csv"…), `logins*.csv` (Firefox), `*1Password*.csv`, `bitwarden*.csv`; Other CSV takes any CSV. The newest wins. Watching stops when a file is found, after 10 minutes, or with **Stop**. The first look into Downloads/Desktop may bring up macOS's own folder-access prompt.
- **Open:** each installed app gets a button (Passwords and Safari; Chrome, Arc, Brave, Edge; Firefox; 1Password 8/7; Bitwarden, else its web vault). Browsers get their password page as a URL (`chrome://password-manager/settings`, `brave://…`, `edge://…`, `about:logins`).
- **Parser additions:** Bitwarden's `login_totp` (an `otpauth://` link or a bare base32 key, named after the item) and several comma-separated URIs in `login_uri`; Firefox's columns needed nothing new (its extra columns are ignored).
- **Statuses:** a password row is Duplicate when the same domains, username (case-insensitive) and password are saved or appeared earlier in the file; Changed when a saved password has the same domains and username. An `otpauth` setup is Authenticator, or Duplicate when the same secret and account is saved. Duplicates can't be checked; Select all / none act on the entries shown.
- **Trash:** `FileManager.trashItem`; Undo moves the file back. A file that isn't a password export is left where it is, with the reason.
- The flow lives in `AppEnvironment.passwordImport`, so watching and the review survive switching Settings tabs.

## Origins: editing a site by hand (1.13, Mac)
- Auth groups everything by **origin**. By default that's the automatic source above (registrable domain, issuer, or "No website"). An origin can also be **edited by hand**: renamed, given several websites (`google.com` and `accounts.google.com`), or be a name without a site ("Acme Logistik").
- **Opening a site's page:** click a source heading in Auth (it highlights, with a chevron on hover), or ⌘K → **Edit Site…** on any password, secret, authenticator or email code. + → **New Site…** starts an empty one. The page replaces the preview in the right pane, inline; esc (or ✕) goes back to the list, and picking a row in the list leaves it too.
- **On the page**, top to bottom:
  - **Site:** name, websites (one row each, + / −) and icon: the website's favicon (default), another of its websites' favicons, the first letter, an SF Symbol, or an emoji. **Save** (or Return in a field) writes them. A website another site already claims is refused with "… belongs to ‹site›. Use Merge Into to join the two."
  - **Logins, secrets and authenticators** filed here, each with **Edit** (the existing forms, after Touch ID for passwords, as before), **Move** (to any other site or automatic group, or "Group by Its Website Again") and **Delete** (inline confirm). **New Login… / New Secret… / New Authenticator…** open the usual forms with the site filled in; what's saved is filed here and the page comes back (esc in the form comes back too).
    - The password generator is the existing one: "Letters & digits" (no special characters) and "With symbols", side by side.
    - New Authenticator takes a base32 key, or an `otpauth://` link pasted into the key field, or a QR code: **Scan on Screen** (the screenshot crosshair; the clipboard is restored) or **From Image…**.
  - **Notes:** free text, any number; Edit and Delete each, **Add Note** (⌘Return). Notes aren't secrets (no Touch ID); they sync end-to-end encrypted with the site.
  - **Documents:** drop files on the page or **Add Files…** (the system file chooser). Each is encrypted on this Mac (AES-GCM, key in the login Keychain) and syncs as an encrypted blob. **Open** (default app), **Quick Look**, **Paste** (as a file into the app the panel opened over), **Remove** (inline confirm). At most 12 per site, 95 MB each. Open, Quick Look and Paste use a decrypted copy in the app's temporary folder, removed at the next launch.
  - **Manage:** **Merge Into ‹site›** (inline confirm) moves every entry, website, note and document into the other site and deletes this one. **Delete Site** (inline confirm) deletes the site, its notes and documents; its entries stay, grouped automatically again.
- **Automatic groups become origins on first edit:** renaming a domain group, adding a note or document, etc. creates an origin claiming that domain (nothing on its entries changes). An issuer group ("Acme Corp") becomes an origin of that name with its entries filed under it.
- **Filing** (PROTOCOL.md → Origins): an entry's own `origin` reference, else the origin's list of entries it can't rewrite (authenticators shared with you, other people's group secrets), else an origin claiming one of its domains, else an origin named like its issuer, else automatic. Moving a password or your own authenticator sets its reference; moving a shared one lists it on the origin.
- Origins with nothing filed under them are listed under **Sites** after the groups (before Me). Search matches a site's name and websites, and finds entries by their site's name.
- **"For ‹site›"** also lists what's filed under an origin claiming the page's domain.
- Touch ID gating is unchanged: revealing, copying, filling or pasting a password still asks, from the list or the edit form.

### As built (1.13)
- Code: `Services/Origins.swift` (model, `OriginDirectory` filing rules, `AuthOriginGrouping`, `OriginStore`, the Keychain backing and `EncryptedFileDocumentVault`), `UI/Panel/OriginPanel.swift` (page state and actions on `PanelViewModel`), `UI/Panel/OriginViews.swift` (`OriginPageView`, `OriginsSection`), `SyncEngine.applyOrigin` / the origin push. Server: category `origin` (migration `008_origins.sql`), personal space only. Tests: `Clipboard2Tests/OriginsTests.swift`.
- Storage: one login-Keychain item per origin (service `<bundle id>.origins`, the payload as its value). It never moves to the shared Keychain: the AutoFill extension doesn't read origins. Documents: `Application Support/…/Origin Documents/<id>.c2doc`, sealed with a 256-bit key in the login Keychain (`<bundle id>.origin-documents-key`); the document id is the AAD.
- Not yet: Windows; backups (`docs/BACKUP-FORMAT.md` has no origins); system AutoFill and the paste icon still match by each password's own sites, not an origin's other websites; origins in groups.

## Not in scope
- Passkeys.
- Windows.
- Reading SMS codes. macOS already offers those from Messages.
- Sharing passwords with contacts. Group sharing works as for secrets.
