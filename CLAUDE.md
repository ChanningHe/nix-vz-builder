# nix-vz-builder

Compatibility: none

An external builder for Nix on macOS: `Sources/` is the host CLI (Objective-C,
Virtualization.framework), `guest/init` is PID 1 of the build VM, `nix/`
packages both.

- Check: `scripts/check` (evaluates the flake, builds the host CLI and guest, lints the shell).
- Test: `just test` boots real VMs and takes about a minute. Run it after any
  change to `Sources/`, `guest/` or `nix/`.
- `tests/conformance/expected` is the list of Linux-sandbox behaviours the
  guest must match. A new guest behaviour gets a probe there.
- `tests/run-e2e.sh` creates its own case-sensitive disk image for the test
  store; do not point `NVB_E2E_STORE` at a directory you care about. Pass `--option builders ""` to any manual `nix build` so a
  configured SSH builder does not take the job.
