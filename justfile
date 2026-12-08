# List available recipes
default:
    @just --list

# Build the guest kernel + initramfs (-> result-guest)
guest:
    nix build .#guest --out-link result-guest

# Run the end-to-end test suite (boots real VMs)
test:
    ./tests/run-e2e.sh

# Remove build artifacts
clean:
    rm -rf .build result-guest
