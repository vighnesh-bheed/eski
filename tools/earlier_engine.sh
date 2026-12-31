#!/usr/bin/env bash
set -euo pipefail

usage="usage: tools/earlier_engine.sh COMMIT OUTPUT"
commit=${1:?$usage}
output=${2:?$usage}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ ! -e "$output" ] || { echo "earlier_engine.sh: $output exists" >&2; exit 1; }
[ -z "$(git -C "$root" status --porcelain)" ] || { echo "earlier_engine.sh: the checkout has changes that are not committed" >&2; exit 1; }
revision=$(git -C "$root" rev-parse --verify "$commit^{commit}")
SOURCE_DATE_EPOCH=$(git -C "$root" log -1 --format=%ct "$revision")
export SOURCE_DATE_EPOCH
mkdir -p "$output/image" "$output/tree"
output=$(cd "$output" && pwd)
git -C "$root" archive HEAD Dockerfile .dockerignore LICENSE THIRD_PARTY_NOTICES.md bench/image.sh docker tools | tar -x -C "$output/tree"
git -C "$root" archive "$revision" src third_party/lua | tar -x -C "$output/tree"
bash "$output/tree/bench/image.sh" --tag "eski:earlier-${revision:0:12}" --revision "$revision" --jobs "${ESKI_BUILD_JOBS:-4}" \
  --manifest "$output/image/image.json" --export "$output/image"
rm -r "$output/tree"
echo "engine of $revision, built by the recipe of $(git -C "$root" rev-parse HEAD): $output"
