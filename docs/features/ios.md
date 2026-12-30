# iOS app (first version)

An iPhone and iPad companion to the Mac app: what you copy on the Mac is on your phone, what you
share on the phone is on the Mac, and Auth's passwords and codes are a tap away. iOS 17+, SwiftUI,
same repo and xcodegen project.

## Scope

| Area | Status |
|---|---|
| Shared code with the Mac app (`Core/`) | Done |
| Copies (history), Saved (folders, slim rows), Auth, Settings; "Me" and each group as sections and chips in Saved and Auth | Done |
| Preview on tap (QuickLook for images and files, full text, links with Open; swipe between items) | Done |
| Item actions: Share (system share sheet with the real image or files), Send to, Save to, Delete (confirmed); same swipes and long-press everywhere; folders rename and delete | Done |
| Editing Auth by hand: logins, secrets, authenticators (setup key or otpauth:// link), notes on a site | Done |
| Groups: create, rename, members and their Send/Secrets access, invite codes, join, leave, delete | Done |
| Sign in with Origin (approval from another device, a new account made on the iPhone, recovery with contacts; docs/features/origin-identity.md); approving devices and vouching for contacts | Done (recovery setup is Mac only) |
| Sync: personal space (clips, folders, secrets, origins), authenticator spaces, groups' Saved and secrets, shared codes; fully automatic, transient failures retried quietly | Done |
| Live sync in front (waiting heads poll), push notifications in the background ("“…” copied on Roham's Mac") | Done |
| Share extension "Share to Clipboard2" (text, links, images, files; previews; Save with label and a searchable personal or group folder; Send To contacts and groups) | Done |
| First sync after sign-in on its own screen with a progress bar and percentage | Done |
| Send To… on a clip (contacts and groups, searchable) | Done |
| SMS codes: "Save Sign-in Code" App Intent + Settings → Set up SMS codes | Done |
| A contact Inbox, groups' history, snippets, sharing authenticator codes, AutoFill | Next |

## Layout

```
Core/                     Compiled by the Mac app, the iOS app and the share extension
  Sync/                   SyncCrypto, SyncAPI, SyncPayload, SyncConfig (unchanged, moved from Clipboard2/Sync)
  Auth/                   TOTP, CodeBatch, SecretExtras, public suffix list, AuthSource, IssuerDomains
  Codes/                  EmailCodeExtractor, SMSCodeExtractor + SMSOriginMatcher (new)
  Clips/                  ClipKind, ContentHasher, ImageProcessor, TextPreview
  Support/Log.swift
iOS/App/                  "Clipboard2 iOS" target: SwiftUI app, AppModel, App Intent
iOS/Shared/               App + extensions: store, session, sync client, importers
iOS/Design/               App + share extension: the design system (below) and the Save/Send pickers
iOS/ShareExtension/       "Clipboard2 Share" target
iOS/Intents/              App + controls extension: the Save Clipboard intent
iOS/Controls/             "Clipboard2 Controls" target (iOS 18+): the Save clipboard control
iOS/Tests/                "Clipboard2 iOS Tests" (Swift Testing, Simulator)
```

The Mac app compiles `Core/` exactly as before; only Mac-specific mappings (payloads to and from
SwiftData models, `AuthSource.of(SecretRef)`, `CodeBatch.make(for: Authenticator)`) stayed in
`Clipboard2/`. The Mac suite is unchanged and green.

## Design (`iOS/Design`)

The iPhone app is the Mac app's sibling: the same look, adapted to touch. Every screen styles
itself through a small design system shared by the app and the share extension:

- **Theme:** spacing, the Mac's corner radii (chips 8, rows 10, cards 14, panel 22), the system
  accent (the Mac has none of its own; blue, like the icon), and the Mac's tints per kind of item:
  links and folders blue, email and phone teal, JSON and commands indigo, credentials orange,
  groups purple, authenticators green, text messages mint. The icon's sky-to-indigo gradient is
  only for hero moments (sign-in, first sync, locked Auth). Light and dark come from the grouped
  system colours (canvas, cards on it, hairline edges).
- **Components:** `ContentBadge` (the Mac's tinted tile: a colour shows its swatch, a link a
  chain, code braces, a credential a shield, images their thumbnail, files a symbol for their
  type), `SourceIcon` (a site's letter on the Mac's stable colour), `FilterChip`/`ChipBar` (the
  Mac panel's chips), cards and card rows, `SectionHeading` ("Today", a site), `EmptyState`,
  `SkeletonRow`, `ToastView` (the Mac's `ActionToast`, with a success haptic and a VoiceOver
  announcement), `CountdownRing` (red for the last 5 s), `TagLabel`, `TileLabel`, `BrandMark`,
  the prominent button, and `SearchHighlight` (matches in yellow, like the Mac).
- **Motion:** `Motion.quick` and `Motion.morph` (the Mac's chip spring), always through
  `.motion(_:value:)` or `withMotion`, which turn into no animation with Reduce Motion.
- **Tab layout** (`TabScreen`): every list tab (Copies, Saved, Auth) has its name and filter chips
  fixed at the top and its search field at the bottom, just above the tab bar. A plain stack, so
  it holds in portrait, landscape and after rotating (the chips used to sit in a `safeAreaInset`
  and ended up over the first row after a rotation). Settings has neither.
- **Screens:** Copies as cards grouped by day, with filter chips (All, Text, Links, Images, Files,
  Saved), type-aware text (a link shows its site, code is monospaced, a colour its swatch, a
  credential stays hidden), images as a wide thumbnail, files by name, size and type. Saved has one
  slim row per folder or item. Saved and Auth show "Me" and each group as sections, with chips
  (All, Me, each group) to pick one. Auth groups cards by site within them, with large monospaced
  codes and a ring; locked, it shows the mark and one Unlock button. Settings starts with the
  account and sync status. On iPad the sections sit in a sidebar.
- **Items** (`ClipActions`, `ItemPreview`): a tap opens the preview, full screen: images, PDFs and
  other files in QuickLook (zoom, every page), text in full and selectable, a link with its address
  and Open; swipe for the next item. Every item has the same commands in its long-press menu, the
  preview's toolbar and its swipes (right: Save or Unsave, Send or Share; left: Delete, Share):
  Copy, Share (the system share sheet with the image or files themselves), Send to, Save to (a
  label and a place, personal or a group's), Delete after a confirmation. Folders rename and delete
  (their contents move up a level, like on the Mac).
- **Other apps** (`AppActions`, `AppActionRunner`, `CalendarEvents`): an item that belongs in another
  app says so. The best action is a button on its card and in its preview; all of them are at the top
  of its menu. Which ones, the best first:

  | Copied | Actions |
  |---|---|
  | Wallet pass (`.pkpass`, one or several) | Add to Wallet (opens in Wallet when it's there already), Rooz, Calendar |
  | Calendar file or text (`.ics`, `.ical`) | Add to Rooz, Add to Calendar |
  | Contact card (`.vcf`, `.vcard` or its text) | Add to Contacts (new, or into an existing contact) |
  | A text with a date (up to 1000 characters) | Add to Rooz, Add to Calendar, with the first line as title and an address as place |
  | A text with an address | Open in Maps, Google Maps |
  | Phone number | Call, Send a message, WhatsApp (with a country code), Add to Contacts |
  | Email address | Write an email, Add to Contacts |
  | Parcel number (UPS; DHL; Austrian and German post) | Track with the carrier, only for numbers with a sure format or check digit |
  | Link, pictures and videos, other files | Open Link, Save to Photos, Save to Files (menu only) |

  Rooz, Google Maps and WhatsApp show only when installed (`LSApplicationQueriesSchemes`). A date counts
  when it's still to come and has a time or a full date; "tomorrow at 3" only on the day it was copied.
  Credentials get no actions. Wallet, Calendar, Contacts and Files add through the system's own sheets,
  so nothing is added without a tap there; calendar access is never asked for. iOS has no reader for
  `.ics`, so `ICSParser` is ours (time zones, Outlook's zone names, all-day, repeats, alerts). Not read:
  `.pkpasses` bundles.
- **Selecting** (`Selection`): Select in a tab's header (or Select in a row's menu) puts circles on
  the rows; a tap toggles, the title counts what's chosen, Select all and Cancel sit beside it, and
  a bar replaces the search field. In Copies and Saved the bar is the same commands for all of
  them at once (Share as one share sheet with every file, image and text, Send to, Save to, Delete
  with one confirmation); in Auth, logins, secrets and notes can be selected (Send to group,
  Delete), codes can't. Folders rest while selecting.
- **Upload state** (`UploadState`): a row whose item isn't on the server yet shows a quiet arrow
  ("Waiting to upload"); one the server refused, or that keeps failing (three pushes in a row),
  shows a warning ("Not uploaded"). The preview says the same, with the reason and Retry; a row's
  menu has Retry upload. Settings counts the changes waiting, deletions included.
- **Editing Auth** (`AuthEditors`, `VaultEdits`): + beside a site (or beside the title) adds a
  login, a secret, an authenticator (setup key or pasted `otpauth://` link, the Mac's advanced
  settings) or a note; long-press or swipe edits, sends a secret to a group, or deletes. Notes live
  in the site's origin (the Mac's hand-edited sites), made on the first note so the Mac files the
  site's entries there too. A group's secret can be changed by its author or the group's owner.
- **Groups** (Settings → Groups, `GroupCenter`): the Mac's group sheet: create, rename, members with
  their Send and Secrets access, remove, invite codes (copy, send with the share sheet, revoke),
  join with a code, leave or delete, each confirmed.
- **Sample data:** Debug builds launched with `-demo` show made-up items (`iOS/App/DemoData.swift`)
  and never sync; `-demoTab saved|auth|settings`, `-demoLocked`, `-demoFirstSync`, `-demoSignIn`,
  `-demoEmpty` and `-demoSignedOut` pick the screen; `-demoFiles <folder>` adds each file in it as a clip. Use it for screenshots, never real data.

`ClipContent` (what a text is) and `FolderCaption` moved from the Mac app to `Core/Clips`, so
both platforms classify and caption alike.

## How it works

### Storage
- **Clips and folders:** one JSON file (`Items.json`) in the App Group container, read and written
  under `NSFileCoordinator` so the app and the share extension never overwrite each other. File
  protection: complete until first unlock. Local history is capped at 1000 items (saved ones kept).
- **Images and files:** decrypted blobs in `Blobs/` (by blob id), shared files in `Files/<item id>/`.
  Thumbnails of the newest 60 image clips are fetched on each sync; full images and files on copy.
- **Session** (token, account key, identity key, space-key pins): Keychain, data-protection keychain,
  `AfterFirstUnlockThisDeviceOnly`, in the shared group `<TEAM>.at.softmaze.Clippy.ios.shared` so the
  share extension can push.
- **Secrets, passwords, authenticator seeds, shared code batches:** the app's own Keychain (not shared
  with the extension).
- **SMS codes:** the app's own Keychain, deleted after 10 minutes.
- **Auth lock** (`AuthLock`): opening the Auth tab asks for Face ID, Touch ID or the passcode
  (`.deviceOwnerAuthentication`), every time, and again when the app comes back from the background
  while Auth shows. Until then Auth shows only "Auth is locked" and Unlock; cancelling stays locked.
  Inside, passwords and codes show and copy without further prompts. Leaving the tab or going to
  the background locks it. A device without a passcode isn't asked.

### Sync (`iOS/Shared/MobileSync.swift`)
Follows PROTOCOL.md → Client sync rules on the shared `SyncAPI`/`SyncCrypto`/payloads:
- Pulls the personal space and every authenticator space (`changes` paging, `resetRequired`
  restart with `full=1`), then `GET /v1/shared-codes`. Each page is applied with one store write.
- Groups: their folders, saved items and (when you may see them) secrets are kept; their history
  isn't, and an item taken out of a group's Saved leaves this device. Origins of the personal space
  are kept for their notes. When sync starts keeping more (`MobileSync.contentVersion`), every
  space is walked from the start once, so items skipped before arrive. Groups and contacts (`direct` spaces) are stored with their names (a
  group's decrypted, a contact's the other member's) and your Send access, for Save and Send To. A
  group or contact whose key doesn't open is skipped without stopping the sync; one that went away
  takes its local data along.
- **Sending** (Send To, Save into a group) stores a copy with a new id in that space, made like the
  Mac's share copy: a contact gets it without your label, a group keeps label and Save (at its top
  level, or in the chosen group folder). Images and files are copied and uploaded again, since blobs
  are sealed per space. Once uploaded, the copy leaves this device; a copy refused for good (no Send
  access, quota) is reported ("Couldn't send to …") and dropped.
- Applies upserts last-write-wins on `updatedAt`; rejects payloads whose `rev` doesn't match
  `updatedAt`; `user` tombstones delete; `trimmed` ones stop tracking a personal history item.
- Space keys are pinned (SHA-256 per space id, like the Mac's `spaceKeyPins`): a swapped key is refused.
- Pushes clips created or changed here (share, paste, save/unsave, label, copy), uploading images,
  thumbnails and files as blobs first; folders renamed here; secrets, authenticators and origins
  edited here (an authenticator added here gets its own space first, like on the Mac); deletes as
  tombstones (an authenticator deletes its whole space). `409` applies the server's version; an
  edit refused for good (someone else's item in a group) is reported once and the server's
  version comes back.
- Content hashes, previews and payload fields are made the same way as on the Mac, so sharing a text
  the Mac already has merges into one item.
- **Live** (`LiveSync`): from launch and on every return to the front, the app asks for heads with
  the `rev` it last synced at; the server holds the request until something is written
  (PROTOCOL.md → Heads), the app syncs and asks again at once. A copy on the Mac is here about a
  second later. Against a server without `rev`: every 20 s. Errors back off 2 s → 30 s.
- **Automatic only:** there's no Sync button or pull-to-refresh. A failed sync is judged by
  `SyncRetry`: rate limits (waiting the server's Retry-After), the network, timeouts and server
  errors are retried quietly with backoff while the data on screen stays; the first-sync screen
  rides out five of them before it offers Try Again. Only a problem the user must act on (storage
  full, clock off) shows, as "Sync needs your attention"; signed out asks to sign in again.
- **Pushes don't wait:** a change here (capture, save, edit, send, delete) is pushed at once on
  its own lane (`AppModel.pushNow`, `MobileSync.pushPending`), not after the next pull or heads
  answer. A sync pushes first, then pulls; thumbnails download after it, apart, so they never
  hold up the next sync, and a re-read of every space (`contentVersion`) never holds back a new
  item. Pushes run one at a time, so an item is never sent twice at once. Each lane runs once
  more when asked while it runs (`CoalescingRunner`).
- **In the background** (PROTOCOL.md → Push): the app registers for remote notifications and sends
  its APNs token for its session (`PUT /v1/push-token`, sandbox for Debug, production otherwise).
  A copy on another device sends an alert with the sealed item; the **Clipboard2 Notifications**
  extension (`iOS/NotificationService`) opens it with the pinned space key, shows
  "“Meeting at 3” copied on Roham's Mac" (passwords and keys read "some text") and stores the clip.
  `content-available` lets iOS wake the app to sync. In front, personal copies don't show a banner
  (Copies updates by itself). Settings → **Notifications** has a switch per source (my devices,
  groups, contacts: notifications-contacts.md → Sources); all off unregisters the device.
- Copies lists history plus saved clips copied again since they were saved (with a bookmark): the
  same text copied on the Mac merges into the saved clip, which used to stay in Saved only.
- `401 unauthenticated` marks the session expired; Copies and Settings ask to sign in again.

### Sign-in
`PasswordSignIn` is the existing flow (prelogin → PBKDF2 → login → unwrap AK and identity key), with
the same KDF safety checks as the Mac. Sessions are registered with `platform: "ios"`
(`SyncConfig.platform`; the Mac sends `macos`).

Sign-in finishes as soon as the keys are unlocked. When nothing was synced on this device yet, the
app then shows the **first sync** on its own screen: a progress bar with a percentage and what it's
doing ("Downloading items… 340", "Loading previews 12 of 60"). `SyncProgress` estimates it: 5 %
connecting, 75 % items, 15 % previews, 5 % shared codes and push. The server doesn't count items, so
each space is measured by its `seq` range from the cursor to its head (`GET /v1/heads`, fetched only
for this sync); without heads every page counts as half of what's left. The bar never goes back
(not on a space reset, not on Try Again) and reaches 100 % only when everything is done. An error
shows with **Try Again** and **Skip for Now** (later syncs carry on from the cursors). Thumbnails
download six at a time.

### Passwordless (docs/features/passwordless.md)
The sign-in screen takes an email or username and offers both ways in; the password stays.
- **Ask My Other Device** (`PasswordlessSignIn.requestAccess`): this iPhone makes its own P-256 key,
  picks a window (1 hour, 1 day, 1 week, or Indefinitely with the typed sentence), shows the number
  big with a countdown and polls every 2 s. A Mac or iPhone that's signed in approves it; the
  account key comes back wrapped to this iPhone's key. The session is a device session: it ends at
  its window (checked at launch, when the app comes to the front and every 5 s while it's there),
  and a 401 means another device signed it out; either way the app signs out and removes everything
  of the account, unsynced clips included.
- **Recover with Contacts** (no signed-in device left): the same window, a number to tell the
  recovery contacts, approvals and the release time (72 h); polled every 15 s, kept in the app's
  Keychain across launches (`RecoveryKeychain`) until it's ready, refused or cancelled.
- **Approving here** (`SecurityCenter`): heads (`security`, `contacts`) are checked every 5 s while
  the app is in front. Settings shows **Needs Your Attention** at the top (and a badge on its tab):
  new devices with three numbers (enabled after 3 s), **Not Now** and **This Wasn't Me**; a
  recovery of this account with **Cancel Recovery**; a contact's recovery to vouch for (number
  matching, the share re-wrapped to their new device); recovery invitations. The number check and
  key wrapping are the Mac's (`PasswordlessCrypto.approval`, `.recoveryApproval`, `Core/Sync/PasswordlessFlow.swift`).
- **Contacts** (Settings → Contacts): add by username, accept or decline requests, and see whom you
  vouch for. Setting up your own recovery contacts stays on the Mac for now.

### Share extension
Activates for text, one web URL, up to 10 images/movies/files. Each text, link or image becomes one
clip; files together become one file clip (at most 10, each ≤ 100 MB sealed). The clip is written
to the shared store first, then pushed directly (up to 15 s); anything unfinished is pushed by the
app next time, and the sheet stays open to say so. Photos are made into clips off the main actor
and upright. iOS kills the extension at about 120 MB, which a 12 MP photo reached at full size, so
extensions decode large photos at a half or a quarter of their size and keep at most 2448 × 1836
pixels' worth (a 12 MP photo becomes 2016 × 1512); the app keeps up to 3072 × 2304
(`ClipImporter.ImageLimits`). PNGs up to that size, screenshots among them, keep their bytes. Signed out, clips stay on the device and join the personal space at sign-in.
Folders (directories) aren't supported yet.

- **Preview:** one page per text, link, image and file, swiped like a photo carousel with page dots
  and "2 of 5". Images and documents show real thumbnails (ImageIO for images, QuickLook thumbnails
  for documents, so a PDF shows its first page), downsampled to the size shown to stay inside the
  extension's ~120 MB. Tapping one opens QuickLook: every page, pinch zoom, swipe between files.
- **Save:** a label and a **Location**, a searchable list (`SaveDestinationPicker`) of the personal
  Saved and its folders, and of each group you may send to and its folders, shown by path
  ("Family ▸ Recipes"). Every word typed must match a part of the path. Saving into a group stores
  the item in that group's space (in that folder); your own copy goes to Copies.
- **Send To** (signed in): contacts and groups with a search field (`SendTargetPicker`), several at
  once; each gets a copy (see Sync → Sending). The button reads **Send** then. A copy refused by the
  server keeps the sheet open with the reason.

The app offers the same picker as **Send To…** in a clip's context menu.

### Saving without opening the app
iOS doesn't let an app watch the clipboard or run in the background, so a copy made on the iPhone
can't reach the Macs on its own. The closest iOS allows is one tap or gesture after copying, which
saves the clipboard and uploads it without opening the app:

- **App Intent "Save Clipboard to Clipboard2"** (`iOS/Intents/SaveClipboardIntent.swift`,
  `openAppWhenRun` false). Input: the clipboard as files (Shortcuts' **Get Clipboard** connects to it
  on its own); text and links become text clips, images image clips, anything else a file clip.
  With no input it reads `UIPasteboard` itself, which may show iOS's **Allow Paste** prompt
  (Settings → Apps → Clipboard2 → Paste from Other Apps → Allow stops it). Errors: the clipboard is
  empty, or pasting wasn't allowed.
- **Save and upload** (`QuickSave`, shared with the share extension): stored in the shared store as a
  copy from this iPhone (merged into the same content if it's there), then `pushPending(within:)`
  on the push lane for up to 20 s, inside App Intents' background time. The push is cancelled at
  the limit (cancelling now reaches the request; before, the limit didn't stop it); what isn't up
  stays `needsPush`, shows as waiting to upload, and the app sends it when it next opens or a push
  wakes it. The intent answers with where the copy is: saved and synced, waiting, kept on this
  iPhone (signed out), or waiting for sign-in again (session ended).
- **App Shortcut** (`Clipboard2Shortcuts`): in Shortcuts, Spotlight and Siri from install,
  "Save clipboard to Clipboard2" and three other phrases.
- **Control** (`Clipboard2 Controls`, iOS 18+, `SaveClipboardControl`): **Save clipboard** for
  Control Center, the Lock Screen and the Action Button; runs the intent with no input.
- **Settings → Save copies without opening the app** (`QuickSaveSetupView`, the step pager
  `SetupPager` shared with SMS setup): Control Center, Lock Screen, Action Button, Back Tap (a
  shortcut with Get Clipboard then Save Clipboard to Clipboard2, picked under Settings →
  Accessibility → Touch → Back Tap → Double Tap), allowing paste, and where saves go.

### SMS codes
iOS apps can't read text messages. Instead:

1. **App Intent "Save Sign-in Code"** (`SaveSignInCodeIntent`), inputs: message text and sender.
   It's an App Shortcut (`Clipboard2Shortcuts`), so the action is in Shortcuts as soon as the app is
   installed, with nothing to import. It runs in the background and returns the code (empty if none).
2. **Extraction** (`Core/Codes/SMSCodeExtractor.swift`): origin-bound codes (`@site.com #123456`,
   last line) → Google's `G-123456` → the Mac's email code rules → the same with hyphenated keywords
   split (`Freigabe-TAN`) → SMS words near a number (`log in`, `Anmeldung`, `security`…).
3. **Which site** (`SMSOriginMatcher`), in order: origin-bound domain → a sender the user assigned
   before → the sender (email address of an iMessage, known short codes such as 22000 → Google,
   sender names, the Mac's issuer table) → `G-` prefix → a domain written in the message → a known
   service named with a capital ("PayPal", "eBay"; everyday words like "Target" are ignored) → the
   site last copied from in Auth within 10 minutes (marked "guessed") → none ("From messages").
4. **Stored like email codes:** only code, site, sender and time; on this device; 10 minutes. Shown
   in Auth under the site (sites with a fresh code first), unplaced ones on top under "From messages".
   **Assign to Site…** on a code fixes it and remembers that sender.

**Setup, honestly:** iOS has no API for an app to create a personal automation, and Shortcuts has no
documented URL for the Automation tab or a new automation (its URL scheme opens the app, a named
shortcut, or a new empty shortcut). An iCloud shortcut link only adds a shortcut, not an automation,
and isn't needed because the action ships with the app. So:
- **One tap:** Settings → **Set up SMS codes** → **Open Shortcuts** (`shortcuts://`).
- **Not one tap (a guide, one step per page with a drawn picture of Shortcuts, `SMSSetupView`,
  `SMSSetupSteps`, `SMSSetupPictures`):** on iOS 27 an automation is a shortcut whose first step is
  the trigger. Automation → + → Automation → Message → open "When I receive a message where" →
  change **Sender** to **Message** and type a single space, remove "Message contains code" →
  Automation on, Confirm Before Run off → Search "Save Sign-in Code" → Message = Shortcut Input,
  Sender = Shortcut Input → Sender → Done. On iOS 26 and earlier each page also shows the older
  wording (Automation tab, Run Immediately, Notify When Run, New Blank Automation).
- **Why a space:** Sender only offers contacts, and the automation can't be turned on until Sender
  is set, so a Sender condition would miss banks and short codes. "Message contains" a space
  matches every text of more than one word, whatever it calls the code (code, PIN, TAN, OTP or
  nothing); only a one-word text such as a bare "482913" is missed. The extractor ignores the rest.
- The last page is a test: paste a message and see the code and site it would save.
- Note: iOS already suggests SMS codes above the keyboard. This feature puts them in Auth under their
  site; it becomes much more useful once codes sync to the Mac (see Next).

## Signing and capabilities

- Developer ID can't sign iOS. The iOS targets use **Apple Development, automatic signing, team
  XWTH2647FF**. Simulator builds are signed to run locally and need no provisioning profile
  (`make ios-build`, `make ios-test`). The Mac targets and `make build` / `make release` are unchanged:
  they only build the `Clipboard2` scheme, which doesn't include the iOS targets.
- Bundle ids: app `at.softmaze.Clippy.ios`, share extension `at.softmaze.Clippy.ios.share`,
  notification service extension `at.softmaze.Clippy.ios.notify`, controls extension
  `at.softmaze.Clippy.ios.controls`.
- Capabilities (all four ids): **App Groups** `group.at.softmaze.Clippy.ios`, **Keychain Sharing**
  `at.softmaze.Clippy.ios.shared`; the app also **Push Notifications** (`aps-environment`:
  development in Debug, production in Release) and the **remote-notification** background mode.
  The entitlements files are generated from project.yml.
- `make ios-build` builds for the Simulator; `make ios-test` runs the tests on `IOS_SIM` (default
  "iPhone 17").

### Owner steps before a device build or TestFlight
1. developer.apple.com → Identifiers: create the App Group `group.at.softmaze.Clippy.ios`.
2. Register App IDs `at.softmaze.Clippy.ios`, `.ios.share`, `.ios.notify` and `.ios.controls`, each
   with **App Groups** (that group) and **Keychain Sharing**. (Xcode's automatic signing can do steps 1–2
   when you build to a device while signed in to the team, but creating them explicitly avoids surprises.)
3. App Store Connect → New App: platform iOS, bundle id `at.softmaze.Clippy.ios`, name "Clipboard2"
   (or the store name you want), SKU of your choice.
4. Export compliance: answered once in App Store Connect ("None of the algorithms mentioned
   above": only Apple's CryptoKit and CommonCrypto). project.yml sets
   `ITSAppUsesNonExemptEncryption: false`, so new builds skip the question and reach testers.
5. Privacy: a privacy policy URL, and the App Privacy answers (email address and user content,
   linked to the user, used for app functionality only; content is end-to-end encrypted).
6. Replace the placeholder app icon (iOS/Resources/Assets.xcassets).
7. Archive: `xcodebuild -scheme "Clipboard2 iOS" -destination 'generic/platform=iOS' archive`, or
   Product → Archive in Xcode, then upload to TestFlight.

## Tests

`iOS/Tests` (Simulator):
- `SMSCodeTests`: 25 message samples (Google `G-`, origin-bound, German "Ihr Code lautet", mTAN with
  amount and IBAN, Freigabe-TAN, Raiffeisen/BAWAG/George/DKB, PayPal, Revolut, N26, WhatsApp,
  Microsoft, iMessage from an email address, a learned sender, and non-codes: tracking numbers,
  promo codes, appointments, chat) for the code and the site; 11 codes in texts that never say
  "code" (PIN, mTAN, OTP, "Use 9921 to verify", Einmalkennwort…); reasons in order; sender keys;
  everyday words; abbreviations; the code store's expiry, de-duplication and learning a sender.
- `MobileSyncTests`: pulling sealed items, rollback and `rev` checks, last-write-wins against a
  local change, tombstones, merging duplicates, delete tombstones, password unlock, space-key pins.
- `SyncProgressTests`: seq-range estimates with and without heads, resuming from a cursor, never
  going backwards (resets, low estimates), previews, 100 % only when done.
- `DestinationsTests`: folder paths (nesting, unknown parents, cycles, depth), Save destinations
  and their search, send targets and their search, where each copy goes (Copies, personal folder,
  group folder, contacts, groups, no Send access, one copy per space), naming groups and contacts,
  the `ios` platform.
- `SendingTests`: one clip per placement, copied files, copies without blobs and per-write fields,
  refused copies reported and dropped, groups giving their folders and saved items (not history),
  a group's secrets only for members who may see them, gone groups, a group with a changed key skipped.
- `EditingTests`: quiet retries (Retry-After, backoff, what's reported, "1 second"), "Me" and groups
  as sections, vault edits (stamping, last write wins, a push racing an edit, tombstones, refusals
  reported once, vaults from earlier builds), notes going into a site's origin, the login, secret
  and authenticator drafts (validation, kept fields, pasted links), deleting and renaming folders.
- `AppActionsTests`: which apps each kind of item is offered to, parcel check digits, dates that count and
  don't, the links handed to other apps, `.ics` files (folded lines, zones, all-day, repeats), Rooz's link.
- `PushLaneTests` (against an in-memory server behind `SyncAPI`'s transport): a change pushed
  without a pull, a sync pushing before it pulls, a push not waiting for a long pull or a re-read,
  two pushes at once sending an item once, what counts as waiting. Also `UploadStateTests` and
  `SelectionTests`.
- `QuickSaveTests` (same server): Save Clipboard stores a copy from this iPhone and uploads it with
  no pull; an upload that doesn't finish in time is cancelled and stays waiting, then the next push
  sends it; signed out it stays local; an ended session keeps it; the same copy twice is one item;
  Shortcuts input as text, link, image and file; empty input; what each outcome says.

Not covered by automated tests: the network round trip against a real server, the share extension
UI, the Shortcuts automation, the control and the paste prompt (manual, below).

## Next

1. Setting up recovery contacts on the iPhone (today on the Mac).
2. Sync SMS codes to the user's Macs (sealed like shared codes, short-lived) so a text on the phone
   fills on the Mac. This is where SMS codes pay off; it needs a protocol addition.
3. A contact Inbox and groups' history (sending works), send to device, snippets.
4. Adding authenticators by QR code, sharing an authenticator's codes, an origin's documents.
5. AutoFill credential provider extension for passwords and one-time codes.
7. A proper iOS app icon (the current one is the Mac icon cropped and flattened).
8. Large file uploads from the share extension via a background `URLSession`.

## Manual test checklist

1. `make ios-build`, run on a Simulator or device, sign in with a sync account → Copies/Saved/Auth fill.
2. Copy text on the Mac → it appears in Copies within about a second while the app is open; tap →
   pasted on iPhone. With the app in the background or closed → a notification "“…” copied on ‹Mac›".
3. Share a Safari link, a photo and a PDF to Clipboard2 (Save on, label, folder) → on the Mac in Saved.
   Share three photos and a PDF: swipe through the previews ("1 of 4"), tap the PDF → all pages, zoom.
   Save → Location → search a group's folder → on the Mac in that group's folder. Send To a contact
   and a group → in the contact's Inbox and in the group on the Mac.
4. Sign in on a fresh install → the sheet closes at once and the first-sync screen counts up to
   100 %; turn on Airplane Mode midway → the error with Try Again.
5. Auth tab → Face ID → codes tick; tap a password → "Password copied" (expires in 90 s), no
   prompt. Cancel Face ID → locked with Unlock. Switch tabs and back, or background the app on
   Auth → asked again.
6. Settings → Set up SMS codes → follow the steps; send yourself "G-123456 is your Google
   verification code" → Auth shows it under google.com for 10 minutes.
7. Saving without opening the app (with the Mac open): copy a text, then say "Save clipboard to
   Clipboard2" → "Saved to Clipboard2.", on the Mac within seconds. Add the **Save clipboard**
   control to Control Center, copy a link and an image, tap it → both on the Mac; the first time iOS
   asks to Allow Paste. Settings → Apps → Clipboard2 → Paste from Other Apps → Allow → no prompt.
   Make the Back Tap shortcut (Get Clipboard → Save Clipboard to Clipboard2), double-tap → no
   prompt. In Airplane Mode → "Saved. It finishes uploading…", the item shows waiting to upload in
   Copies, and goes up when the app opens online.
