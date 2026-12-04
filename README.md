# NotMuch Rust for iPhone

This is a native SwiftUI smoke test for iPhone running iOS 17 or later. It
opens one screen. A future mail client will talk to the existing Rust server.

In the public GitHub repository, open **Actions → Build iPhone IPA → Run
workflow**. On a successful run, download the artifact and extract the IPA.
The IPA is unsigned. Sign and install it on your iPhone using your Apple
Account and a sideloading tool such as iloader or SideStore. With a free
Apple Account, refresh the signing before the seven-day expiry.

For Linux setup, see [SideStore's prerequisites](https://docs.sidestore.io/docs/installation/prerequisites.html).
On a Mac with full Xcode and XcodeGen, run `bash scripts/build-ipa.sh` to
produce the same IPA in `dist/`.
