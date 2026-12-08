# nix-vz-builder

A Linux builder for Nix on Apple Silicon Macs. When Nix needs to build an
`aarch64-linux` or `x86_64-linux` derivation, it starts a short-lived VM on
Virtualization.framework, runs the build inside it, and puts the outputs in
your local store. There is no SSH, no remote store and no long-running VM.

It plugs into Nix's
[`external-builders`](https://nix.dev/manual/nix/2.34/command-ref/conf-file#conf-external-builders)
experimental feature.

## Requirements

- Apple Silicon Mac, macOS 14 or later
- Nix 2.32 or later
- nix-darwin that manages Nix (`nix.enable = true`), for the setup below
- A case-sensitive Nix store volume is recommended; check with
  `diskutil info /nix`. On a case-insensitive one, a package whose output has
  two file names differing only in case fails to build.
- For `x86_64-linux` builds: Rosetta (`softwareupdate --install-rosetta` if
  it is not installed)

## Install

Add the flake input, import the module and enable it:

```nix
{
  inputs.nix-vz-builder.url = "github:ChanningHe/nix-vz-builder";

  # in your nix-darwin configuration:
  imports = [ inputs.nix-vz-builder.darwinModules.default ];
  programs.nix-vz-builder.enable = true;
}
```

Then run `darwin-rebuild switch`. The host program and the guest kernel and
initramfs are built by the flake; nothing else needs installing.

## Quick start

Build something that is not in any binary cache, so the VM has to run:

```sh
nix build --no-link -L --impure --expr '
  with (builtins.getFlake "nixpkgs").legacyPackages.aarch64-linux;
  runCommand "hello-vm-${toString builtins.currentTime}" { } "uname -sm; touch $out"'
```

The build log shows `Linux aarch64`. Replace `aarch64-linux` with
`x86_64-linux` to build through Rosetta.

## Configuration

```nix
programs.nix-vz-builder = {
  enable = true;
  cpus = 6;                                 # vCPUs per build VM, default 4
  memoryBytes = 12 * 1024 * 1024 * 1024;    # RAM per build VM, default 8 GiB
  scratchBytes = 32 * 1024 * 1024 * 1024;   # build dir + new outputs, default 32 GiB
  debug = false;                            # keep kernel boot messages in build logs
};
```

`memoryBytes` and `cpus` apply to each VM, and Nix runs up to `max-jobs` of
them at once. A VM does not give memory back to macOS until its build ends,
and the build directory lives in that memory, so keep `memoryBytes` times
`max-jobs` within what the Mac has. Nix's own `timeout` setting stops a build
VM that runs too long. `scratchBytes` is a sparse file that only uses the space a
build writes and is deleted when the build ends; a build that needs more
fails with a message naming this option.

## What to expect

- The build runs as the unprivileged user `nixbld` (uid 1000), on a Linux
  filesystem local to the VM. Outputs are copied to the host store when the
  build succeeds.
- Only fixed-output derivations (fetchers) get network access.
- If you have SSH remote builders configured, Nix sends a build to a
  matching remote builder first. Pass `--option builders ""` to keep a build
  on this machine.

## Limits

- Derivations that require the `kvm` system feature, such as NixOS VM tests,
  are rejected: the build VM has no nested virtualization.
- `i686-linux` is not supported.
- An output cannot be copied to a macOS store if it has a file name that is
  not valid UTF-8, or two names that differ only in Unicode normalization;
  the build fails at the end with a message saying so.
- Files the guest reads from the store carry the macOS extended attribute
  `com.apple.provenance`. A build that copies extended attributes
  (`cp --preserve=xattr`) or archives them behaves differently from Linux.
- `--keep-failed` does not keep the build directory; it lives inside the VM.
- The guest can read the whole host store, like a build with
  `sandbox = false`.

## Development

```sh
just test    # boots real VMs; about one minute
```

## License

MIT, see [LICENSE](LICENSE).
