#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: docker/prepare.sh [--scoped] [DIRECTORY]" >&2
  echo "Creates random passwords and an ACL file for compose.yaml, or for compose.scoped.yaml with --scoped." >&2
  exit 2
}

scoped=0
if [ "${1:-}" = --scoped ]; then scoped=1; shift; fi
[ $# -le 1 ] || usage
case "${1:-}" in -*) usage ;; esac
directory=${1:-$(dirname "${BASH_SOURCE[0]}")/private}
[ ! -e "$directory" ] || { echo "prepare.sh: $directory exists; remove it to start over" >&2; exit 1; }
umask 077
mkdir -p "$directory"

login() {
  local name=$1 password hash
  shift
  password=$(od -An -v -N24 -tx1 /dev/urandom | tr -d ' \n')
  hash=$(printf %s "$password" | sha256sum | cut -d' ' -f1)
  printf '%s\n' "$password" >"$directory/$name.password"
  printf 'user %s on #%s %s\n' "$name" "$hash" "$*" >>"$directory/users.acl"
}

printf 'user default off\n' >"$directory/users.acl"
login health -@all +ping
if [ "$scoped" = 1 ]; then
  login operator '~* &* +@all clearance:* trust:* owner-operator'
  login curator '~* &* +@all -@admin -@dangerous +ft.dropindex clearance:* trust:*'
  login app '~* &* +@all -@admin -@dangerous clearance:* trust:* owners:*'
  login agent-alice '%R~kb:* ~mem:* ~doc:* ~idx:* +@all -@admin -@dangerous clearance:* trust:* owner:alice'
else
  login operator '~* &* +@all'
  login app '~* &* +@all -@admin -@dangerous'
fi
chmod 0644 "$directory/users.acl" "$directory/health.password"
echo "created $directory with the logins $(sed -n 's/^user \([a-z-]*\) on .*/\1/p' "$directory/users.acl" | tr '\n' ' ')"
