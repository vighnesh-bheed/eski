#!/usr/bin/env bash
set -euo pipefail

archive=${1:?usage: test/release/install.sh ARCHIVE}
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends libssl3t64 libunwind8 liblzma5 >/dev/null
else
  dnf install -y -q 'libssl.so.3()(64bit)' 'libunwind.so.8()(64bit)' 'liblzma.so.5()(64bit)' tar gzip >/dev/null
fi
work=$(mktemp -d)
tar -xzf "$archive" -C "$work"
cd "$work"/eski-*
mkdir data
./bin/eski -v
./bin/eski --bind 127.0.0.1 --port 6399 --dir data --appendonly yes >server.log 2>&1 &
server=$!
answer=
for _ in $(seq 1 100); do
  if { exec 3<>/dev/tcp/127.0.0.1/6399; } 2>/dev/null; then
    printf 'SET greeting hello\r\nGET greeting\r\n' >&3
    IFS= read -r -t 5 -u 3 first
    IFS= read -r -t 5 -u 3 size
    IFS= read -r -t 5 -u 3 answer
    break
  fi
  sleep 0.1
done
[ "${first%$'\r'} ${size%$'\r'} ${answer%$'\r'}" = '+OK $5 hello' ] || { cat server.log; exit 1; }
kill -TERM "$server"
wait "$server"
echo "installed and answered on $(. /etc/os-release && echo "$PRETTY_NAME")"
