#!/usr/bin/env bash
# Host CLI cases that need no VM: how it reads an untrusted build request and
# what run.sh it writes. A --guest-dir that does not exist makes the CLI stop
# after writing <topTmpDir>/.nvb and before booting anything; how that stop
# is worded depends on the machine (CI runners cannot virtualize at all), so
# no case looks at it.
#
# usage: host-cases.sh <path to nix-vz-builder>
set -euo pipefail

cli=$1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/top/build" "$work/store"

failures=0
store="\"$work/store\""
sh='"/bin/sh"'

# run <version> <builder> <args> <env> <realStoreDir>: all raw JSON fragments.
run() {
  printf '{"version":%s,"system":"aarch64-linux","builder":%s,"args":%s,"env":%s,"inputPaths":[],"outputs":{"out":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-x"},"storeDir":"/nix/store","realStoreDir":%s,"tmpDir":"%s/top/build","tmpDirInSandbox":"/build","topTmpDir":"%s/top"}' \
    "$1" "$2" "$3" "$4" "$5" "$work" "$work" >"$work/request.json"
  rm -rf "$work/top/.nvb"
  rc=0
  "$cli" --guest-dir "$work/no-guest" --cpus 2 "$work/request.json" >/dev/null 2>"$work/stderr" || rc=$?
}

bad() {
  echo "FAIL $1: $2" >&2
  sed 's/^/    /' "$work/stderr" | head -n 3 >&2
  failures=$((failures + 1))
}

# rejected <name> <stderr substring> <run args...>: the request is refused
# with exit 1 and that message before anything is written for the guest.
rejected() {
  local name=$1 message=$2
  shift 2
  run "$@"
  if [ "$rc" != 1 ]; then
    bad "$name" "exit $rc, want 1"
  elif ! grep -qF -- "$message" "$work/stderr"; then
    bad "$name" "stderr lacks '$message'"
  elif [ -e "$work/top/.nvb/run.sh" ]; then
    bad "$name" "run.sh was written"
  else
    echo "ok   $name"
  fi
}

# script_has <name> <run.sh line> <run args...>: the request is accepted and
# run.sh has exactly that line.
script_has() {
  local name=$1 line=$2
  shift 2
  run "$@"
  if [ ! -e "$work/top/.nvb/run.sh" ]; then
    bad "$name" "the request was not accepted: no run.sh"
  elif ! grep -qxF -- "$line" "$work/top/.nvb/run.sh"; then
    bad "$name" "run.sh lacks the line: $line"
  else
    echo "ok   $name"
  fi
}

deep=$(printf '[%.0s' {1..600})$(printf ']%.0s' {1..600})
bom=$'\xef\xbb\xbf'

rejected version-unsupported 'unsupported build request version 2' 2 "$sh" '[]' '{}' "$store"
rejected version-not-integer 'field "version" is not an integer' true "$sh" '[]' '{}' "$store"
rejected version-fraction 'field "version" is not an integer' 1.0 "$sh" '[]' '{}' "$store"
rejected json-trailing-comma 'invalid JSON' 1 "$sh" '[],' '{}' "$store"
rejected json-nesting 'nesting deeper than' 1 "$sh" "$deep" '{}' "$store"
rejected json-lone-surrogate 'unpaired surrogate' 1 "$sh" '[]' '{"V":"\ud800"}' "$store"
rejected json-overlong-utf8 'invalid JSON' 1 "$sh" '[]' "{\"V\":\"$(printf '\xc0\x80')\"}" "$store"
rejected args-wrong-type 'cannot parse build request' 1 "$sh" '[1]' '{}' "$store"
rejected env-wrong-type 'cannot parse build request' 1 "$sh" '[]' '{"V":1}' "$store"
rejected env-name-dash 'invalid environment variable name' 1 "$sh" '[]' '{"-x":"1"}' "$store"
rejected env-name-equals 'invalid environment variable name' 1 "$sh" '[]' '{"a=b":"1"}' "$store"
rejected env-name-empty 'invalid environment variable name' 1 "$sh" '[]' '{"":"1"}' "$store"
rejected env-value-nul 'contains a NUL character' 1 "$sh" '[]' '{"V":"a\u0000b"}' "$store"
rejected args-nul 'contains a NUL character' 1 "$sh" '["a\u0000"]' '{}' "$store"
rejected builder-nul 'contains a NUL character' 1 '"/bin/s\u0000h"' '[]' '{}' "$store"
rejected builder-equals 'contains "="' 1 '"/nix/store/h-a=b/bin/sh"' '[]' '{}' "$store"
rejected store-dir-nul 'contains a NUL character' 1 "$sh" '[]' '{}' '"/x\u0000y"'
rejected feature-kvm "requires system feature 'kvm'" 1 "$sh" '[]' '{"requiredSystemFeatures":"big-parallel kvm"}' "$store"

script_has quote-single "  'V=it'\\''s' \\" 1 "$sh" '[]' '{"V":"it'"'"'s"}' "$store"
# shellcheck disable=SC2016 # the JSON carries a literal $HOME and backticks
script_has quote-dollar-backtick "  'V=\$HOME \`id\`' \\" 1 "$sh" '[]' '{"V":"$HOME `id`"}' "$store"
script_has leading-bom-kept "  'V=${bom}x' \\" 1 "$sh" '[]' '{"V":"﻿x"}' "$store"
script_has nfd-kept "  'V=$(printf 'e\xcc\x81')' \\" 1 "$sh" '[]' "{\"V\":\"$(printf 'e\xcc\x81')\"}" "$store"
script_has cores-capped "  'NIX_BUILD_CORES=2' \\" 1 "$sh" '[]' '{"NIX_BUILD_CORES":"99"}' "$store"
script_has cores-zero-means-all "  'NIX_BUILD_CORES=2' \\" 1 "$sh" '[]' '{"NIX_BUILD_CORES":"0"}' "$store"
script_has cores-below-cap-kept "  'NIX_BUILD_CORES=1' \\" 1 "$sh" '[]' '{"NIX_BUILD_CORES":"1"}' "$store"
script_has argv0-basename "exec /bin/env -i -a 'prog' \\" 1 '"/a/b/prog"' '[]' '{}' "$store"
script_has argv-quoted "  '/bin/sh' '-c' 'a b' '' '--'" 1 "$sh" '["-c","a b","","--"]' '{}' "$store"

if [ "$failures" != 0 ]; then
  echo "$failures host case(s) failed" >&2
  exit 1
fi
echo "all host cases passed"
