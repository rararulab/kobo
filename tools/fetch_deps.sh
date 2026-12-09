#!/usr/bin/env bash
# Only needed behind an HTTP(S) proxy: fills Zig's package cache with curl, after which `zig build`
# needs no network. Zig 0.16 cannot fetch through a proxy itself (codeberg.org/ziglang/zig/issues/35294);
# delete this script once Kobo is on a Zig with that fixed.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -nE 's/^ *\.url = "([^"]+)",$/\1/p' build.zig.zon | while read -r url; do
  curl -fsSL --retry 3 -o "$tmp/${url##*/}" "$url"
  zig fetch "$tmp/${url##*/}"
done
