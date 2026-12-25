# Privacy

WCRefine for Mac is local-only software. It does not include telemetry,
analytics, crash upload, remote configuration, advertising, or a network SDK.

## Data the plugin can access

When the corresponding feature is enabled, the injected dylib can read fields
from message objects inside the running WeChat process:

- message type and server message ID;
- sender, recipient and group identifiers;
- message text for the memory-only recall-content cache;
- incoming message text inspected by the optional automatic red-packet and
  transfer-receipt features;
- recent transfer IDs and amounts for the default-off automatic receipt flow;
- message timestamps;
- names already visible in the message or entered by the user;
- sender, recipient and message text used to decide whether a message block applies;
- session, contact, search-result (including files/links/media and Favorites),
  Moments (`Sns` feeds, likes/comments, and interaction inbox), VoIP invite,
  picker, and notification identifiers inspected in memory to conceal selected
  Private Friends (`"私密好友"`) while locked, plus local search-box or `#wcrmy`
  chat-box unlock commands intercepted before any network send;
- window sharing state for the screenshot-control feature and Private Friends
  overlays.

The plugin does not read `contact.db` or message databases directly, and
Private Friends never mutates or deletes WeChat's local SQLite databases.

## Memory-only data

Recall text is held in process memory only while content capture is enabled or
needed by the recall-notification workflow. It is capped, replaced by newer
messages and cleared when capture is disabled or the module is uninstalled.
Recent original-ID sessions and automatic receipt IDs are also memory-only.
Automatic receipt checks for duplicates across chats using the account, receipt
type and transaction or packet ID. Queued items reserve their IDs only while
pending. Once submission starts, up to 4,096 keys are kept per process for 10
minutes, including across feature toggles. Enabling receipt alone does not
activate the session list or the recall cache. Switching accounts stops the
receipt observer without changing other features. The plugin clears the parsed
amount when an attempt finishes. Native message objects can remain in memory
while callbacks finish. Exiting WeChat clears the in-memory queues and keys.

When enabled, automatic receipt calls WeChat's own native red-packet and
transfer services inside the WeChat process. The plugin does not contact
Tencent servers directly and does not store passwords or verification codes.

## Local persistent data

The plugin uses the enhanced copy's own WeChat container for:

- `NSUserDefaults` preferences such as feature toggles, templates, target
  sessions, blocked-session IDs, blocked message types and pet appearance;
- a SHA-256 digest of the WeChat account ID for each enabled automatic
  red-packet or transfer setting;
- a contact-name cache:
  `Library/Application Support/WCRefine/contact-names.plist` (selected Private
  Friends are excluded from learning and persistence here);
- a dedicated Private Friends store:
  `~/Library/Application Support/WCRefine/private-friends.plist` (inside the
  active WeChat container, with up to eight `private-friends-*.plist` backups);
- up to eight configuration backups under
  `Library/Application Support/WCRefine/backups/`.

Because the main enhanced copy keeps WeChat's original bundle identifier, it
shares the original WeChat data container. A multi-instance copy changes the
bundle identifier and is intended to receive its own container.

## Private Friends ("私密好友")

Private Friends keeps all configuration and state strictly local:

- **Dedicated `0600` atomic storage**: Settings, concealed-username lists,
  private display names, and password verifiers live only in
  `~/Library/Application Support/WCRefine/private-friends.plist` (never in
  `NSUserDefaults`). Writes use a temporary file with `0600` permissions
  followed by an atomic rename.
- **HMAC-SHA256 account slot keys**: Per-account slots are keyed by an
  `HMAC-SHA256` digest over the account `wxid` using a locally generated
  16-byte random `pepper`, rather than storing raw account IDs as slot keys.
- **PBKDF2-HMAC-SHA256 (`120000` rounds) & zero plaintext passwords**: Unlock
  passwords and optional disable passwords are never stored in plaintext.
  Verifiers use a 16-byte random salt with `120000` rounds of
  `PBKDF2-HMAC-SHA256` and constant-time comparison; imported `WCRefine-S`
  SHA-256 hashes are wrapped in salted `120000`-round `PBKDF2-HMAC-SHA256` and
  transparently upgraded on verification.
- **Screen-capture protection (`NSWindowSharingNone`)**: The Private Friends
  Manager window, non-activating HUD toast, and optional Unread Dot overlay all
  enforce `NSWindowSharingNone`, remaining excluded from window capture even
  when general screenshot-detection bypass is enabled for WeChat. The optional
  desk-pet unread color alert applies an ephemeral in-memory hue override to
  the floating pet without modifying the user's saved normal pet hue preference.
- **Pure in-memory & UI-layer concealment (zero SQLite mutation)**: Concealment
  across sessions, contacts, global/per-chat resource search
  (`message_resource.db` files/links/media), Favorites search
  (`favorite_fts.db`) and Favorites list views, Moments feeds, third-party
  Moments likes/comments, Moments interaction inbox and unread counts, VoIP
  invites, pickers, and notifications operates strictly in memory and read-only
  UI layers while locked—never modifying or deleting any WeChat SQLite database
  or cached object, and restoring everything intact upon unlock.
- **Tier-2 plugin isolation**: Selected or concealed Private Friends are
  isolated across other WCRefine modules—**AutoReceive** skips concealed
  sessions while locked, **FloatingID** (`WCROriginalID`) excludes concealed
  sessions from recent-session tracking and pet ID copy, **Recall** suppresses
  forwarded recall notifications and excludes concealed entries from target
  pickers while locked, **ContactName** never writes selected Private Friends
  into `contact-names.plist`, and **GroupLeave** suppresses leave notifications
  involving concealed targets while locked.

## Exported configuration

The export action writes a plist chosen by the user. It includes keys beginning
with `WCRefineMac`, the learned contact-name cache, the current revision and the
plugin version. Automatic receipt settings, account digests, and all Private
Friends data (`WCRefineMacPrivateFriend*` and `private-friends.plist`) are
excluded from general exports, imports and configuration backups. Exporting
Private Friends requires explicit authentication in `"私密好友"`; importing
`WCRefine-S` ZIP archives extracts in memory via `zlib` without writing
temporary files to disk. Treat any exported file as personal data. It does not
include message bodies.

## Logs and clipboard

The management App may write an installation log under
`~/Library/Logs/WCRefineForMac.log`. The message-repeat module may write
diagnostic state to `~/Library/Logs/WCRefine/message-repeat.log`, and the
automatic receipt module may write diagnostic state to
`wcrefine-autoreceive.log` inside the active WeChat container's temporary
directory; those logs exclude raw message bodies and concealed Private Friend
records. Private Friends enforces zero sensitive logging
(never logging passwords, verifiers, SHA-256 digests, `wxid`s, usernames, or
private display names) and never reads the clipboard without an explicit paste
or import click. The original-ID feature writes the selected session ID to the
macOS general pasteboard when the user clicks the pet (skipped if the session
is a concealed Private Friend).

## Cleanup

Quit the enhanced copy and move `~/Applications/WCRefine-WeChat.app` to the
Trash. That does not remove the original WeChat installation or its data.
The manager's "清理本地残留…" command then lists WCRefine files that are no
longer in use: diagnostics, the share-extension host, a removed multi-instance
container, and the `WCRefine` directory left inside the shared WeChat
container. The WeChat container itself, its caches and its preferences file
are not deleted. Preferences shared with WeChat start unticked; choosing them
removes only keys that start with `WCRefineMac`. As a safeguard against
accidental loss of concealed-friend lists and password verifiers,
`"清理本地残留…"` does not list `private-friends.plist` separately; instead, any
leftover directory containing `private-friends.plist` or
`backups/private-friends-*.plist` is flagged with a warning and defaults to
unchecked (unticked). Chosen files go to the Trash. A still-installed copy is
omitted. Running apps are asked to quit and are never force-quit; if one stays
open, its files are left in place.
