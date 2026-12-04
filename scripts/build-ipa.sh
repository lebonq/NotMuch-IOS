#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
project_dir="$PWD"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT

xcodegen generate
xcodebuild -project NotMuchRustIOS.xcodeproj \
    -scheme NotMuchRustIOS \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$build_dir/DerivedData" \
    CODE_SIGNING_ALLOWED=NO build

app="$build_dir/DerivedData/Build/Products/Release-iphoneos/NotMuchRustIOS.app"
test -x "$app/NotMuchRustIOS"
mkdir -p "$build_dir/Payload" dist
ditto "$app" "$build_dir/Payload/NotMuchRustIOS.app"
(
    cd "$build_dir"
    zip -qr NotMuchRustIOS-unsigned.ipa Payload
)
mv "$build_dir/NotMuchRustIOS-unsigned.ipa" "$project_dir/dist/"
