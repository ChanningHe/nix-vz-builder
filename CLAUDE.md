# nix-vz-builder

Compatibility: none

An external builder for Nix on macOS: `Sources/` is the host CLI (Swift,
Virtualization.framework), `guest/init` is PID 1 of the build VM, `nix/`
packages both.

- Check: `.claude/check` (builds the host CLI and guest, lints the shell).
- Test: `just test` boots real VMs and takes about a minute. Run it after any
  change to `Sources/`, `guest/` or `nix/`.
- `tests/conformance/expected` is the list of Linux-sandbox behaviours the
  guest must match. A new guest behaviour gets a probe there.
- The test store must be on a case-sensitive volume; `tests/run-e2e.sh`
  creates one. Pass `--option builders ""` to any manual `nix build` so a
  configured SSH builder does not take the job.
