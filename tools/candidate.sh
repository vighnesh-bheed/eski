#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
output=${1:?usage: tools/candidate.sh OUTPUT}
[ ! -e "$output" ] || { echo "candidate.sh: $output exists" >&2; exit 1; }
[ -z "$(git -C "$root" status --porcelain)" ] || { echo "candidate.sh: the checkout has changes that are not committed" >&2; exit 1; }
mkdir -p "$output"/{packages,image,build}
output=$(cd "$output" && pwd)
revision=$(git -C "$root" rev-parse HEAD)
SOURCE_DATE_EPOCH=$(git -C "$root" log -1 --format=%ct)
export SOURCE_DATE_EPOCH
git -C "$root" archive "$revision" sdk integrations | tar -x -C "$output/build"

engine() {
  bash "$root/bench/image.sh" --tag "${ESKI_IMAGE_TAG:-eski:candidate}" --revision "$revision" --jobs "${ESKI_BUILD_JOBS:-4}" \
    --manifest "$output/image/image.json" --export "$output/image"
  python3 -I "$root/tools/release.py" engine --manifest "$output/image/image.json" --output "$output/packages"
}

python() {
  "${PYTHON:-python3}" -m venv "$output/build/tools"
  "$output/build/tools/bin/pip" install -q build==1.6.1 twine==7.0.0
  for folder in sdk/python integrations/mcp; do
    "$output/build/tools/bin/python" -m build -q --outdir "$output/build/dist" "$output/build/$folder"
  done
  "$output/build/tools/bin/twine" check --strict "$output"/build/dist/*
  cp "$output"/build/dist/* "$output/packages/"
}

typescript() {
  cd "$output/build/sdk/typescript"
  npm ci --ignore-scripts --no-audit --no-fund
  npm run -s build
  npm pack --silent --pack-destination "$output/packages"
}

rust() {
  cd "$output/build/sdk/rust"
  CARGO_TARGET_DIR="$output/build/target" cargo package --locked --allow-dirty
  cp "$output"/build/target/package/*.crate "$output/packages/"
}

parts=(engine python typescript rust)
running=()
for part in "${parts[@]}"; do
  (set -e; "$part") >"$output/build/$part.log" 2>&1 &
  running+=($!)
done
failed=0
for index in "${!parts[@]}"; do
  if wait "${running[$index]}"; then
    echo "built ${parts[$index]}"
  else
    echo "candidate.sh: ${parts[$index]} failed" >&2
    tail -n 40 "$output/build/${parts[$index]}.log" >&2
    failed=1
  fi
done
[ "$failed" = 0 ] || exit 1

python3 -I "$root/tools/release.py" collect --manifest "$output/image/image.json" "$output/packages"
python3 -I "$root/tools/release.py" verify --revision "$revision" "$output/packages"
