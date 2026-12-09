# NotMuch Rust for iPhone

This native SwiftUI client runs on iPhone with iOS 17 or later. Connect the
iPhone to Tailscale using the same login that generated the pairing code.
Enter the server’s HTTPS address and pairing code, or tap **Scan pairing QR
code** to fill both fields. Check the displayed server address, then tap
**Pair and show mail**.

The app pages through any notmuch search, filtered by account or across All
accounts, with mailboxes and smart folders from the server. Pull down to
refresh. Loaded pages always come from one database revision: when mail changes
while paging, the app reloads them from the first page.

**Offline mail list.** After pairing with a server that advertises `mail_index`,
the iPhone automatically downloads message summaries. Inbox, All Mail, unread
and label lists work offline, including configured account scopes. Opening a
message or attachment and running a search require a connection. Under
**Settings › Offline mail**, check list storage and progress, pause the download
or turn it off and clear the list. Clearing leaves pending edits available for
delivery and review. Older servers continue to support online browsing.

**Changes made offline.** Label changes, read/unread and archive apply to the
selected messages in the offline list. The journal keeps each change with a
stable operation ID and replays its explicit label additions and removals when
the server returns. If the server keeps label history, the most recent change
to the same label wins. Conflicts and failed edits remain available for review.
Moving mail to a folder and sending require a connection.
**Disconnect** asks whether to keep changes not yet sent (they are sent the next time
this iPhone connects to the same server) or discard them.

The server session is saved in this device’s Keychain. Use
**Disconnect** to remove the saved login from the app.

Tap a message’s sender or subject to open its conversation. The selected
message opens in a card with recipients, labels, attachment details, and
selectable plain text. Expand other messages or reveal quoted text as needed.
The server's reading preference decides whether an opened unread message is
marked read immediately, after two seconds, or never.

Compose saves versioned drafts on the server. If a draft changed on another
device, the app shows which fields differ and lets you keep the server version
or your edits. After **Send**, **Undo send** stays available while the server's
undo delay runs. A delivery whose response was lost stays in Outbox for review
and blocks new sends until reviewed. Retrying an uncertain delivery requires
confirming that you checked Sent.

## New-mail notifications

Open **Settings → Notifications** and turn on **New-mail notifications**. Each
new message gets its own notification with its sender and subject; tap it to
open the conversation. Existing mail stays silent. The server decides which
mail counts, with the same settings as the desktop and the PWA: all mail, the
inbox or chosen smart folders, muted accounts, quiet hours, and whether the
sender and subject are shown. An administrator can change them on this screen.
The server needs `[notifications] enabled = true`; it needs no VAPID key.

A free Apple Account cannot sign apps for Apple's push service, so the app
checks the server itself. While it is open, new mail is announced within
seconds. Otherwise iOS runs the check through Background App Refresh, at times
it chooses, often every 15 minutes to a few hours, and more often when you use
the app regularly. Keep **Settings → General → Background App Refresh** on for
NotMuch Rust; quitting the app from the app switcher stops background checks
until you open it again.

In the public GitHub repository, open **Actions → Build iPhone IPA → Run
workflow**. On a successful run, download the artifact and extract the IPA.
The IPA is unsigned. Sign and install it on your iPhone using your Apple
Account and a sideloading tool such as iloader or SideStore. With a free
Apple Account, refresh the signing before the seven-day expiry.

For Linux setup, see [SideStore's prerequisites](https://docs.sidestore.io/docs/installation/prerequisites.html).
On a Mac with full Xcode and XcodeGen, run `bash scripts/build-ipa.sh` to
produce the same IPA in `dist/`.

## Comparing screens with the PWA

Pushes to `feat/` branches and pull requests run the iPhone unit tests. To also
capture screens, manually run **Test iPhone app**. The workflow reuses the unit
test build for screenshots and publishes the `iphone-screenshots` artifact after
capture. It renders each screen in light and dark from the disposable data in
`UITests/Fixtures/mail.json`.

```sh
gh workflow run test-ios.yml --ref <branch>                      # all screens
gh workflow run test-ios.yml --ref <branch> -f screens=features   # recently added views
gh workflow run test-ios.yml --ref <branch> -f screens=keyboard   # typed-input states
gh workflow run test-ios.yml --ref <branch> -f screens=search     # Search only
```

The features set covers saved searches, Search results, suggestions (`tag:`, `from:`,
`to:`, a typed prefix, a label after another term), Save as folder, empty, error and
offline searches, expanded reader recipients, plain-text reading, a reply, the send and
discard confirmations, the Insert menu, move confirmation, notification settings,
offline changes, and editors for accounts, contacts, groups, labels and smart folders.
The keyboard set types into Search, Compose recipients, and label filters or creation
fields. It waits for the relevant suggestions or action with the software keyboard open.
Empty, error and offline searches change the fixture in the test (`"status"` and
`"unreachable": true` are fixture-only route keys).

To capture the PWA with the same data and pair the two sets
side by side, run:

```sh
bash scripts/compare-screens.sh /path/to/NotMuchRustGui /path/to/iphone-screenshots out/
```

This needs Node with the PWA's `web/` dependencies installed, and Python with Pillow.
