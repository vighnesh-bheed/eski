#!/usr/bin/env bash
set -euo pipefail

usage="usage: test/release/packages.sh python|mcp|typescript|go|rust PACKAGES SERVER"
kind=${1:?$usage}
packages=$(cd "${2:?$usage}" && pwd)
server=$(realpath "${3:?$usage}")
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/eski-package.XXXXXX")
cd "$work"
serve() { python3 -I "$root/sdk/contract/harness.py" --server "$server" --directory "$work" -- "$@"; }

case "$kind" in
  python | mcp)
    "${PYTHON:-python3}" -m venv env
    export PATH="$work/env/bin:$PATH" PYTHONDONTWRITEBYTECODE=1
    folder=$root/sdk/python
    pip install -q -r "$root/sdk/python/requirements-test.txt" "$packages"/eski-*.whl
    if [ "$kind" = mcp ]; then
      folder=$root/integrations/mcp
      pip install -q "$packages"/eski_mcp-*.whl
    fi
    cp -r "$folder/tests" "$folder/pyproject.toml" "$folder/README.md" .
    serve python -m pytest -q
    ;;
  typescript)
    printf '{"name": "consumer", "private": true, "type": "module"}\n' >package.json
    npm install --ignore-scripts --no-audit --no-fund "$packages"/eski-*.tgz typescript@7.1.2 @types/node@26.1.1 >/dev/null
    cp -r "$root/sdk/typescript/test" "$root/sdk/typescript/tsconfig.json" "$root/sdk/typescript/README.md" .
    npx tsc -p tsconfig.json --noEmit --skipLibCheck false
    serve node --test --test-concurrency=1 --test-force-exit "test/*.test.ts"
    ;;
  go)
    mkdir module consumer
    git -C "$root" archive HEAD:sdk/go | tar -x -C module
    cp "$root"/sdk/go/*_test.go consumer/
    rm module/*_test.go
    cd consumer
    go mod init example.com/consumer 2>/dev/null
    go mod edit -replace github.com/vighnesh-bheed/eski/sdk/go=../module
    go mod tidy 2>/dev/null
    python3 -I "$root/sdk/contract/harness.py" --server "$server" -- go test -count=1 .
    ;;
  rust)
    mkdir crate consumer consumer/src
    tar -xzf "$packages"/eski-*.crate -C crate --strip-components=1
    cp -r "$root/sdk/rust/tests" consumer/
    cd consumer
    touch src/lib.rs
    cat >Cargo.toml <<'T'
[package]
name = "consumer"
version = "0.0.0"
edition = "2024"
[dependencies]
eski = { path = "../crate" }
serde_json = "1"
[dev-dependencies]
tokio = { version = "1", features = ["macros", "net", "io-util", "rt-multi-thread", "time"] }
T
    python3 -I "$root/sdk/contract/harness.py" --server "$server" -- cargo test -q -- --test-threads=1
    ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
echo "the $kind package passed"
