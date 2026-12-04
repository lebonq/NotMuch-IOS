#!/usr/bin/env bash
# Builds side-by-side PWA / iPhone screenshots from the shared UI fixtures.
#
# usage: scripts/compare-screens.sh <NotMuchRustGui dir> <iPhone screenshots dir> <output dir>
#
# The iPhone screenshots come from the "iPhone screenshots" workflow artifact
# (or a local `xcodebuild test -only-testing:NotMuchRustIOSUITests` run on a Mac).
set -euo pipefail

rust_dir="$(cd "$1" && pwd)"
ios_dir="$(cd "$2" && pwd)"
out_dir="$(mkdir -p "$3" && cd "$3" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
port="${PW_PORT:-4319}"

npm --prefix "$rust_dir/web" run dev -- --port "$port" --strictPort >"$out_dir/vite.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for _ in $(seq 60); do
    curl -fsS "http://127.0.0.1:$port/" >/dev/null 2>&1 && break
    sleep 0.5
done

node "$here/capture-pwa.mjs" "$rust_dir/web" "http://127.0.0.1:$port" "$out_dir/pwa"
python3 -I "$here/pair-screens.py" "$out_dir/pwa" "$ios_dir" "$out_dir/side-by-side"
echo "Side-by-side images: $out_dir/side-by-side"
