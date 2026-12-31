#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
value() { sed -n "s/^ARG $1=//p" "$root/Dockerfile" | head -n 1; }
release=$(value ODIN_RELEASE)
sum=$(value ODIN_SHA256)
archive="$HOME/odin-archive/$release.tar.gz"
mkdir -p "$HOME/odin-archive" "$HOME/odin/$release"
[ -f "$archive" ] || curl -fsSL --retry 3 --max-time 300 -o "$archive" "https://github.com/odin-lang/Odin/releases/download/$release/odin-linux-amd64-$release.tar.gz"
printf '%s  %s\n' "$sum" "$archive" | sha256sum -c -
tar -xzf "$archive" -C "$HOME/odin/$release" --strip-components=1 --no-same-owner
ln -sfn "$HOME/odin/$release" "$HOME/odin/current"
"$HOME/odin/current/odin" version
