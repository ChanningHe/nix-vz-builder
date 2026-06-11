#!/bin/bash
# End-to-end test: build an aarch64-linux derivation through the real VM
# path against a throwaway chroot store.
set -euo pipefail
cd "$(dirname "$0")/.."

make build
GUEST=$(nix build .#guest --no-link --print-out-paths)
STORE=${NVB_E2E_STORE:-/private/tmp/nvb-e2e-store}
if [ -e "$STORE" ]; then
  chmod -R u+w "$STORE" 2>/dev/null || true
  rm -rf "$STORE"
fi

EXTERNAL_BUILDERS=$(printf '[{"systems":["aarch64-linux","x86_64-linux"],"program":"%s","args":["--guest-dir","%s","--debug"]}]' \
  "$PWD/.build/release/nix-vz-builder" "$GUEST")

build_fixture() {
  nix build --store "$STORE" \
    --extra-experimental-features external-builders \
    --option external-builders "$EXTERNAL_BUILDERS" \
    --option builders "" \
    --print-build-logs --no-link --print-out-paths \
    ".#$1"
}

check_fixture() {
  local attr=$1 expected=$2 out arch
  out=$(build_fixture "$attr")
  arch=$(cat "$STORE$out/arch")
  echo "--- $attr: $out (arch: $arch)"
  [ "$arch" = "$expected" ] || { echo "FAIL: $attr expected '$expected', got '$arch'"; exit 1; }
}

check_fixture e2e-fixture aarch64
check_fixture e2e-fixture-x86 x86_64

# Failure path: build must fail with the builder's exit code, and the last
# log line before exit must survive the console drain.
echo "--- e2e-fail: expecting exit 7 + tail line"
fail_log=$(build_fixture e2e-fail 2>&1 || true)
echo "$fail_log" | grep -q "FINAL_LINE_BEFORE_FAILURE" || { echo "FAIL: lost tail output"; exit 1; }
echo "$fail_log" | grep -q "exit code 7" || { echo "FAIL: wrong/missing exit code"; exit 1; }

echo "PASS"
