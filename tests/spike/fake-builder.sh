#!/bin/bash
# Phase 0 spike: a fake external builder that validates the external-builders
# protocol against real Nix without any VM. It dumps the build.json it
# receives, fakes the build by creating the output paths directly, and
# exercises the \x02 handshake.
set -euo pipefail

json="${@: -1}"

# Persist what we received for inspection.
spike_dir="${NVB_SPIKE_DIR:-/tmp/nvb-spike}"
mkdir -p "$spike_dir"
cp "$json" "$spike_dir/build.json"
{
  echo "argv: $0 $*"
  echo "cwd: $(pwd)"
  echo "uid: $(id -u) ($(id -un))"
  env | sort
} > "$spike_dir/invocation.txt"

# Handshake: tell Nix the build environment is ready.
printf '\2\n'

echo "fake-builder: received build.json with keys: $(jq -r 'keys | join(", ")' "$json")"
echo "fake-builder: system=$(jq -r .system "$json")"
echo "fake-builder: builder=$(jq -r .builder "$json")"

# Fake the build: create each output path with marker content.
# Outputs are logical store paths; materialize them under realStoreDir.
storeDir=$(jq -r .storeDir "$json")
realStoreDir=$(jq -r .realStoreDir "$json")
for outpath in $(jq -r '.outputs[]' "$json"); do
  real="${outpath/#$storeDir/$realStoreDir}"
  echo "fake-builder: materializing $real"
  mkdir -p "$real"
  echo "built by fake-builder for $(jq -r .system "$json")" > "$real/marker"
done

echo "fake-builder: done"
exit 0
