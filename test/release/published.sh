#!/usr/bin/env bash
set -euo pipefail

version=${1:?usage: test/release/published.sh VERSION OUTPUT}
output=${2:?usage: test/release/published.sh VERSION OUTPUT}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "published.sh: malformed version" >&2; exit 1; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
repository=vighnesh-bheed/eski
mkdir "$output"
output=$(cd "$output" && pwd)
registry=$(mktemp -d "${TMPDIR:-/tmp}/eski-registry.XXXXXX")

gh release download "v$version" --repo "$repository" --dir "$output"
python3 -I "$root/tools/release.py" verify "$output"
for file in "$output"/*; do gh attestation verify "$file" --repo "$repository" >/dev/null; done

for project in eski eski-mcp; do
  python3 -m pip download -q --no-deps --only-binary :all: -d "$registry" "$project==$version"
done
(cd "$registry" && npm pack --silent "eski@$version" >/dev/null)
for file in "$registry"/*; do cmp "$file" "$output/$(basename "$file")"; done

mkdir "$registry/approved" "$registry/crate"
curl -fsSL --max-time 60 -A eski-release-check "https://static.crates.io/crates/eski/eski-$version.crate" | tar -xz -C "$registry/crate"
tar -xzf "$output/eski-$version.crate" -C "$registry/approved"
diff -r --exclude=.cargo_vcs_info.json "$registry/approved" "$registry/crate"
GOPROXY=https://proxy.golang.org go list -m "github.com/$repository/sdk/go@v$version"
echo "the registries hold the packages of the release"
