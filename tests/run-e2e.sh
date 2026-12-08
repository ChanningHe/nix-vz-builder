#!/usr/bin/env bash
# End-to-end test: builds the fixtures in tests/conformance/fixtures.nix
# through the real VM path against a throwaway store, then compares every
# check with tests/conformance/expected and prints a summary table.
#
# The throwaway store lives on a case-sensitive sparse image under .build/:
# a case-insensitive store breaks substitution (ncurses terminfo names
# collide). NVB_E2E_STORE=<dir> uses a directory instead; it is wiped first,
# but only if it is empty or was made by this script. NVB_E2E_TIMEOUT bounds
# all store builds together (seconds).
set -euo pipefail
cd "$(dirname "$0")/.."

EXPECTED=tests/conformance/expected
WORK=$PWD/.build/e2e
LOGS=$WORK/logs
RESULTS=$WORK/results
IMAGE=$WORK/nvb-e2e.sparseimage
MOUNTPOINT=$WORK/mnt
IMAGE_SIZE=20g
TOTAL_TIMEOUT=${NVB_E2E_TIMEOUT:-1800}
KILL_GRACE_SECONDS=30
STORE_MARKER=.nvb-e2e-store
# Several vCPUs: the guest's shutdown races virtiofs only then.
GUEST_CPUS=4
QUIET_GUEST_MEMORY_BYTES=$((12 << 30))
SPARSE_FILE_MAX_KIB=1024

# The host has ssh remote builders; without this x86_64 leaves the machine.
NIX=(nix --extra-experimental-features 'nix-command flakes')
NIX_BUILD=("${NIX[@]}" build --option builders "")

mounted=""
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  if [ -n "$mounted" ]; then
    if hdiutil detach "$MOUNTPOINT" -quiet || hdiutil detach "$MOUNTPOINT" -force -quiet; then
      rmdir "$MOUNTPOINT"
    else
      echo "e2e: warning: could not detach $MOUNTPOINT" >&2
    fi
  fi
  rm -f "$IMAGE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "== building host CLI, guest, timeout(1) and jq"
HOST_CLI=$("${NIX_BUILD[@]}" --no-link --print-out-paths .#host-cli)
GUEST=$("${NIX_BUILD[@]}" --no-link --print-out-paths .#guest)
COREUTILS=$("${NIX_BUILD[@]}" --no-link --print-out-paths --inputs-from . nixpkgs#coreutils)
JQ=$("${NIX_BUILD[@]}" --no-link --print-out-paths --inputs-from . nixpkgs#jq.bin)

rm -rf "$LOGS" "$RESULTS"
mkdir -p "$LOGS"
: >"$RESULTS"

if [ -n "${NVB_E2E_STORE:-}" ]; then
  STORE=$NVB_E2E_STORE
  if [ -e "$STORE" ]; then
    if [ -n "$(ls -A "$STORE")" ] && [ ! -e "$STORE/$STORE_MARKER" ]; then
      echo "e2e: refusing to wipe $STORE: it is not empty and was not made by this script" >&2
      exit 1
    fi
    chmod -R u+w "$STORE"
    rm -rf "$STORE"
  fi
  mkdir -p "$STORE"
  : >"$STORE/$STORE_MARKER"
else
  if mount | grep -qF " on $MOUNTPOINT "; then
    hdiutil detach "$MOUNTPOINT" -force -quiet
  fi
  rm -f "$IMAGE"
  mkdir -p "$MOUNTPOINT"
  hdiutil create -quiet -size "$IMAGE_SIZE" -type SPARSE -fs 'Case-sensitive APFS' \
    -volname nvb-e2e "$IMAGE"
  hdiutil attach -quiet -nobrowse -noautoopen -owners on -mountpoint "$MOUNTPOINT" "$IMAGE"
  mounted=1
  STORE=$MOUNTPOINT/store
fi

EXTERNAL_BUILDERS=$(printf '[{"systems":["aarch64-linux","x86_64-linux"],"program":"%s","args":["--guest-dir","%s","--cpus","%s","--debug"]}]' \
  "$HOST_CLI/bin/nix-vz-builder" "$GUEST" "$GUEST_CPUS")
# The shutdown race needs a guest this large and a quiet kernel console; it
# never showed up with --debug or with the default memory.
QUIET_BUILDERS=$(printf '[{"systems":["aarch64-linux"],"program":"%s","args":["--guest-dir","%s","--cpus","6","--memory-bytes","%s"]}]' \
  "$HOST_CLI/bin/nix-vz-builder" "$GUEST" "$QUIET_GUEST_MEMORY_BYTES")
DEADLINE=$((SECONDS + TOTAL_TIMEOUT))

# build <log-name> <nix build args>...: out paths on stdout, log in $LOGS.
build() {
  local log=$LOGS/$1.log left=$((DEADLINE - SECONDS))
  shift
  echo "== building $*" >&2
  if [ "$left" -le 0 ]; then
    echo "e2e: total timeout of ${TOTAL_TIMEOUT}s used up" >"$log"
    return 124
  fi
  "$COREUTILS/bin/timeout" --foreground --kill-after="$KILL_GRACE_SECONDS" "$left" \
    "${NIX_BUILD[@]}" --store "$STORE" \
    --extra-experimental-features external-builders \
    --option external-builders "${BUILDERS:-$EXTERNAL_BUILDERS}" \
    --print-build-logs --no-link --print-out-paths \
    "$@" 2>"$log"
}

record() {
  local name=$1 result=$2 detail=${3:-}
  printf '%s %s %s\n' "$name" "$result" "$detail" >>"$RESULTS"
  printf 'CHECK %s %s %s\n' "$name" "$result" "$detail"
}

build_failure() {
  echo "build failed: $(grep -m1 'error:' "$LOGS/$1.log" || tail -n 1 "$LOGS/$1.log")"
}

# record_pass <check> <log-name>: a host-side check passes only if its build
# booted a VM; an output that came from anywhere else proves nothing.
record_pass() {
  if grep -q 'nix-vz-builder: starting' "$LOGS/$2.log"; then
    record "$1" PASS
  else
    record "$1" FAIL "no VM started"
  fi
}

# output_left <attr>: prints what is left of the outputs of <attr> in the
# store, nothing if none is registered or on disk.
output_left() {
  local paths p
  # shellcheck disable=SC2016 # ${o} is Nix
  if ! paths=$("${NIX[@]}" eval --raw ".#$1" --apply 'd: toString (map (o: d.${o}.outPath) (d.outputs or [ "out" ]))'); then
    echo "cannot evaluate the output paths"
    return
  fi
  for p in $paths; do
    if "${NIX[@]}" path-info --store "$STORE" "$p" >/dev/null 2>&1; then
      echo "$p is valid"; return
    elif [ -e "$STORE$p" ] || [ -L "$STORE$p" ]; then
      echo "$p left on disk"; return
    fi
  done
}

# check_copy_refused <check> <attr> <log text>: the build must fail while
# copying its output to the host store, and leave nothing behind.
check_copy_refused() {
  local left
  if build "$1" ".#$2" >/dev/null; then
    record "$1" FAIL "build succeeded"
  elif ! grep -q "$3" "$LOGS/$1.log"; then
    record "$1" FAIL "no '$3' in the log; $(build_failure "$1")"
  elif left=$(output_left "$2") && [ -n "$left" ]; then
    record "$1" FAIL "$left"
  else
    record_pass "$1" "$1"
  fi
}

# probe_results <system> <log-name>: record the PROBE lines of a build log.
probe_results() {
  local system=$1 name result detail
  while read -r name result detail; do
    record "$system/$name" "$result" "$detail"
  done < <(sed -nE 's/.*PROBE ([^ ]+ (PASS|FAIL).*)$/\1/p' "$LOGS/$2.log" | awk '!seen[$1]++')
}

# Prints what is wrong with the conformance output tree, nothing if it is right.
integrity_problem() {
  local d=$1
  [ "$(cat "$d/data" 2>/dev/null)" = data ] || { echo "data missing or wrong"; return; }
  [ "$(cat "$d/data-hardlink" 2>/dev/null)" = data ] || { echo "data-hardlink missing or wrong"; return; }
  [ "$(readlink "$d/link")" = data ] || { echo "link is not a symlink to data"; return; }
  [ "$(cat "$d/bin/tool" 2>/dev/null)" = "$(printf '#!/bin/sh\necho tool')" ] || { echo "bin/tool missing or wrong"; return; }
  [ -n "$(find "$d/bin/tool" -perm 0555)" ] || { echo "bin/tool mode is not 0555"; return; }
  [ "$(cat "$d/unreadable" 2>/dev/null)" = unreadable ] || { echo "unreadable (mode 0 in the build) missing or wrong"; return; }
  [ -d "$d/empty" ] || { echo "empty/ missing"; return; }
  [ -z "$(ls -A "$d/empty")" ] || { echo "empty/ is not empty"; return; }
  [ ! -e "$d/.probe" ] || echo "probe scratch dir left in output"
}

check_conformance() {
  local out problem
  if out=$(build conformance-aarch64 .#e2e-conformance); then
    problem=$(integrity_problem "$STORE$out")
    if [ -z "$problem" ]; then record_pass out-integrity conformance-aarch64; else record out-integrity FAIL "$problem"; fi
  else
    record out-integrity FAIL "$(build_failure conformance-aarch64)"
  fi
  probe_results aarch64 conformance-aarch64

  build conformance-x86_64 .#e2e-conformance-x86 >/dev/null || true
  probe_results x86_64 conformance-x86_64
}

check_leftover_process() {
  local out files links foreign
  if ! out=$(build leftover-process .#e2e-leftover-process); then
    record leftover-process FAIL "$(build_failure leftover-process)"
    return
  fi
  files=$(find "$STORE$out" -type f | wc -l | tr -d ' ')
  links=$(find "$STORE$out" -type l | wc -l | tr -d ' ')
  foreign=$(find "$STORE$out" -type f -exec grep -L '^benign$' {} + | wc -l | tr -d ' ')
  if [ "$files" = 400 ] && [ "$links" = 400 ] && [ "$foreign" = 0 ]; then
    record_pass leftover-process leftover-process
  else
    record leftover-process FAIL "$files files, $links symlinks, $foreign files with foreign content (want 400, 400, 0)"
  fi
}

# check_content <check> <attr> <expected content>
check_content() {
  local out
  if ! out=$(build "$1" ".#$2"); then
    record "$1" FAIL "$(build_failure "$1")"
  elif [ ! -f "$STORE$out" ] || [ "$(cat "$STORE$out")" != "$3" ]; then
    record "$1" FAIL "$out is not a file containing '$3'"
  else
    record_pass "$1" "$1"
  fi
}

check_multi_output() {
  local outs contents
  if ! outs=$(build multi-output '.#e2e-multi-output^*'); then
    record multi-output FAIL "$(build_failure multi-output)"
    return
  fi
  contents=$(for p in $outs; do cat "$STORE$p"; done | sort | tr '\n' ' ') || true
  if [ "$contents" = "dev out " ]; then record_pass multi-output multi-output; else record multi-output FAIL "outputs hold '$contents'"; fi
}

# With this single-user throwaway store Nix dispatches a kvm derivation only
# if system-features lists kvm (through the daemon it does not need to);
# claim it so the request reaches nix-vz-builder, which must refuse.
check_kvm_rejected() {
  local name=kvm-rejected@$1 log=kvm-$1
  if build "$log" --option extra-system-features kvm ".#$2" >/dev/null; then
    record "$name" FAIL "build succeeded"
  elif grep -q 'nix-vz-builder: error:.*kvm' "$LOGS/$log.log"; then
    record "$name" PASS
  else
    record "$name" FAIL "no nix-vz-builder error mentioning kvm; $(build_failure "$log")"
  fi
}

check_fixture_arch() {
  local out arch
  if ! out=$(build "$1" ".#$2"); then
    record "$1" FAIL "$(build_failure "$1")"
    return
  fi
  arch=$(cat "$STORE$out/arch" 2>/dev/null) || true
  if [ "$arch" = "$3" ]; then record_pass "$1" "$1"; else record "$1" FAIL "arch is '$arch'"; fi
}

# The build must fail with the builder's exit code, and the last log line
# before exit must survive the console drain.
check_fixture_fail() {
  local log=$LOGS/fixture-fail.log
  local rc=0
  build fixture-fail .#e2e-fail >/dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    record fixture-fail FAIL "build succeeded"
  elif [ "$rc" -eq 124 ]; then
    record fixture-fail FAIL "$(build_failure fixture-fail)"
  elif ! grep -q FINAL_LINE_BEFORE_FAILURE "$log"; then
    record fixture-fail FAIL "lost tail output"
  elif ! grep -q "exit code 7" "$log"; then
    record fixture-fail FAIL "wrong or missing exit code"
  else
    record_pass fixture-fail fixture-fail
  fi
}

check_sparse_output() {
  local out kib
  if ! out=$(build sparse-output .#e2e-sparse-output); then
    record sparse-output FAIL "$(build_failure sparse-output)"
    return
  fi
  kib=$(du -k "$STORE$out/sparse" | cut -f1)
  if [ "$kib" -lt "$SPARSE_FILE_MAX_KIB" ]; then
    record_pass sparse-output sparse-output
  else
    record sparse-output FAIL "256 MiB file with 1 byte of data takes $kib KiB on the host"
  fi
}

check_symlink_output() {
  local out
  if ! out=$(build symlink-output .#e2e-symlink-output); then
    record symlink-output FAIL "$(build_failure symlink-output)"
  elif [ ! -L "$STORE$out" ] || [ "$(readlink "$STORE$out")" != /dev/null ]; then
    record symlink-output FAIL "$out is not a symlink to /dev/null"
  else
    record_pass symlink-output symlink-output
  fi
}

check_no_shebang_builder() {
  local left
  if build no-shebang-builder .#e2e-no-shebang-builder >/dev/null; then
    record no-shebang-builder FAIL "build succeeded"
  elif left=$(output_left e2e-no-shebang-builder) && [ -n "$left" ]; then
    record no-shebang-builder FAIL "$left"
  else
    record_pass no-shebang-builder no-shebang-builder
  fi
}

# Every variable of the derivation reaches the builder unchanged, and no
# shell variable is added on the way.
check_builder_env() {
  local out drv problem
  if ! out=$(build builder-env .#e2e-builder-env); then
    record builder-env FAIL "$(build_failure builder-env)"
    return
  fi
  if ! drv=$("${NIX[@]}" derivation show --store "$STORE" .#e2e-builder-env); then
    record builder-env FAIL "cannot show the derivation"
    return
  fi
  # shellcheck disable=SC2016 # $vars are jq variables
  problem=$("$JQ/bin/jq" -rn --rawfile got "$STORE$out" --argjson drv "$drv" '
    ($got | split("\u0000") | map(select(. != ""))) as $entries
    | ($entries | map(split("=")[0])) as $names
    | ["SHLVL", "OPTIND", "PPID", "IFS", "_"] as $shell
    | ([$drv.derivations[].env | to_entries[] | "\(.key)=\(.value)"] - $entries) as $missing
    | ($shell - ($shell - $names)) as $added
    | if $missing != [] then "missing or changed: \($missing | map(split("=")[0]) | join(" "))"
      elif $added != [] then "added: \($added | join(" "))"
      else empty end') || problem="cannot compare the environment"
  if [ -z "$problem" ]; then record_pass builder-env builder-env; else record builder-env FAIL "$problem"; fi
}

check_output_xattr() {
  local out attrs
  if ! out=$(build output-xattr .#e2e-output-xattr); then
    record output-xattr FAIL "$(build_failure output-xattr)"
    return
  fi
  # macOS tags every file this process creates with com.apple.provenance.
  attrs=$(/usr/bin/xattr "$STORE$out/f" | grep -vx com.apple.provenance | tr '\n' ' ') || true
  if [ -z "$attrs" ]; then
    record_pass output-xattr output-xattr
  else
    record output-xattr FAIL "extended attributes on the host: $attrs"
  fi
}

# Kernel messages of every VM run above: virtio-fs requests failing at
# shutdown mean the guest powered off before the share was drained.
check_quiet_shutdown() {
  local noisy
  if ! BUILDERS=$QUIET_BUILDERS build late-release .#e2e-late-release >/dev/null; then
    record quiet-shutdown FAIL "$(build_failure late-release)"
    return
  fi
  noisy=$(grep -l 'virtio-fs:.*failed' "$LOGS"/*.log | xargs -n1 basename | tr '\n' ' ') || true
  if [ -z "$noisy" ]; then record quiet-shutdown PASS; else record quiet-shutdown FAIL "in $noisy"; fi
}

check_conformance
check_content plain-file-output e2e-plain-file hi
check_multi_output
check_leftover_process
check_content offline-fod e2e-offline-fod "offline fod"
check_kvm_rejected env e2e-feature-reject
check_kvm_rejected structured e2e-feature-reject-structured
check_fixture_arch fixture-aarch64 e2e-fixture aarch64
check_fixture_arch fixture-x86_64 e2e-fixture-x86 x86_64
check_fixture_fail
check_copy_refused copy-collision e2e-copy-collision 'File exists'
check_copy_refused copy-non-utf8 e2e-copy-non-utf8 'cannot copy output'
check_sparse_output
check_symlink_output
check_content structured-attrs e2e-structured-attrs "structured attrs ok"
check_no_shebang_builder
check_builder_env
check_output_xattr
check_quiet_shutdown

echo
echo "== summary (logs in $LOGS)"
status=0
awk '
  NR == FNR {
    if ($0 ~ /^#/ || NF == 0) next
    want[$1] = $2; order[++n] = $1; next
  }
  !($1 in got) { got[$1] = $2; detail[$1] = substr($0, length($1) + length($2) + 3, 100) }
  END {
    fmt = "%-36s %-8s %-8s %s\n"
    printf fmt, "CHECK", "EXPECTED", "ACTUAL", "DETAIL"
    for (i = 1; i <= n; i++) {
      name = order[i]; actual = (name in got) ? got[name] : "MISSING"
      if (actual == want[name]) ok++; else bad++
      printf fmt, name, want[name], actual, detail[name]
    }
    for (name in got) if (!(name in want)) {
      bad++
      printf fmt, name, "UNLISTED", got[name], detail[name]
    }
    printf "\n%d of %d checks as expected\n", ok, n
    exit (bad > 0)
  }
' "$EXPECTED" "$RESULTS" || status=1
echo "total time: ${SECONDS}s"
exit "$status"
