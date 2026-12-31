#!/bin/bash
set -u
LC_ALL=C
host=${ESKI_READY_HOST:-127.0.0.1}
port=${ESKI_READY_PORT:-6399}
user=${ESKI_READY_USER:-}
file=${ESKI_READY_PASSWORD_FILE:-}

fail() {
  printf 'not ready: %s\n' "$1" >&2
  exit 1
}

ask() {
  local word
  printf '*%d\r\n' "$#" >&3
  for word in "$@"; do printf '$%d\r\n%s\r\n' "${#word}" "$word" >&3; done
  answer=
  IFS= read -r -t 3 -u 3 answer
  answer=${answer%$'\r'}
}

trap 'fail "the server closed the connection"' PIPE
{ exec 3<>"/dev/tcp/$host/$port"; } 2>/dev/null || fail "nothing answers on port $port"
if [ -n "$user" ]; then
  [ -r "$file" ] || fail "the password file cannot be read"
  IFS= read -r password <"$file"
  ask AUTH "$user" "$password"
  [ "$answer" = +OK ] || fail "the login was refused"
fi
ask PING
[ "$answer" = +PONG ] || fail "the server does not take commands yet"
