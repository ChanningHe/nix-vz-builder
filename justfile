prefix := env_var_or_default("PREFIX", "/usr/local")
bin := ".build/release/nix-vz-builder"

# List available recipes
default:
    @just --list

# Compile the host CLI and sign it with the virtualization entitlement
build:
    swift build -c release
    codesign --force --sign - --entitlements vz.entitlements {{bin}}

# Build the guest kernel + initramfs (-> result-guest)
guest:
    nix build .#guest --out-link result-guest

# Install the signed binary to $PREFIX/bin (run `just build guest` first)
install:
    # No dependency on `build` on purpose: `sudo just install` must never run
    # swift build as root (it leaves root-owned artifacts in .build/).
    @test -x {{bin}} || { echo "run 'just build' first"; exit 1; }
    install -d {{prefix}}/bin
    install {{bin}} {{prefix}}/bin/nix-vz-builder
    codesign --force --sign - --entitlements vz.entitlements {{prefix}}/bin/nix-vz-builder

# Run the end-to-end test suite (boots real VMs)
test:
    ./tests/run-e2e.sh

# Remove build artifacts
clean:
    rm -rf .build result-guest
