# NotMuch Rust for iPhone

This native SwiftUI client runs on iPhone with iOS 17 or later. Connect the
iPhone to Tailscale using the same login that generated the pairing code.
Enter the server’s HTTPS address and pairing code, or tap **Scan pairing QR
code** to fill both fields. Check the displayed server address, then tap
**Pair and show mail**.

The app shows the 20 most recent messages with colored tag badges. Pull down to
refresh. The server session is saved in this device’s Keychain. Use
**Disconnect** to remove the saved login from the app.

Tap a message’s sender or subject to open its conversation. The selected
message opens in a card with recipients, labels, attachment details, and
selectable plain text. Expand other messages or reveal quoted text as needed.

In the public GitHub repository, open **Actions → Build iPhone IPA → Run
workflow**. On a successful run, download the artifact and extract the IPA.
The IPA is unsigned. Sign and install it on your iPhone using your Apple
Account and a sideloading tool such as iloader or SideStore. With a free
Apple Account, refresh the signing before the seven-day expiry.

For Linux setup, see [SideStore's prerequisites](https://docs.sidestore.io/docs/installation/prerequisites.html).
On a Mac with full Xcode and XcodeGen, run `bash scripts/build-ipa.sh` to
produce the same IPA in `dist/`.
