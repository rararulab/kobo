#!/usr/bin/env bash
# Only needed behind an HTTP(S) proxy: fills Zig's package cache with curl and git, after which
# `zig build` needs no network. Zig 0.16 cannot fetch through a proxy itself
# (codeberg.org/ziglang/zig/issues/35294); delete this once Kobo is on a Zig with that fixed.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Fetches every dependency a build.zig.zon lists, then theirs.
fetch_all() {
  local url src hash
  for url in $(sed -nE 's/^ *\.url = "([^"]+)",$/\1/p' "$1"); do
    src="$tmp/${url##*[/#]}"
    if [[ $url == git+* ]]; then
      url=${url#git+}
      git init -q "$src"
      git -C "$src" fetch -q --depth 1 "${url%#*}" "${url#*#}"
      git -C "$src" checkout -q FETCH_HEAD
      rm -rf "$src/.git"
    else
      curl -fsSL --retry 3 -o "$src" "$url"
    fi
    hash=$(zig fetch "$src")
    echo "$hash"
    if [[ -f zig-pkg/$hash/build.zig.zon ]]; then fetch_all "zig-pkg/$hash/build.zig.zon"; fi
  done
}
fetch_all build.zig.zon
