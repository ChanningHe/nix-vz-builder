# nix-vz-builder

An open-source native Linux builder for Nix on macOS — a from-scratch
reimplementation of the closed-source `determinate-nixd builder`.

It plugs into the [`external-builders`](https://nix.dev/manual/nix/2.34/command-ref/conf-file#conf-external-builders)
experimental feature (Nix ≥ 2.32): whenever Nix needs to realise an
`aarch64-linux` or `x86_64-linux` derivation, it execs this program, which
boots a sub-second ephemeral VM on Virtualization.framework, runs the
build inside it, and lets the outputs land directly in the host store via
virtiofs. No SSH, no remote-store copying, no long-running VM, no VM-side
state or GC.

## How it works

```
nix-daemon ──exec──> nix-vz-builder <build.json>
                       │  parses builder/args/env from build.json
                       │  writes <topTmpDir>/.nvb/run.sh   (pre-quoted exec script)
                       │  prints \x02 handshake to Nix
                       ▼
              VZVirtualMachine (1 vCPU, 8 GiB by default; configurable)
                kernel  = stock nixpkgs aarch64 kernel (binary cache)
                initrd  = busybox + fuse/virtiofs/overlay modules (~1.5 MiB)
                virtiofs "nix-store" = realStoreDir  -> /nix/store (rw)
                virtiofs "nvb-top"   = topTmpDir     -> /nvb/top, /build
                virtiofs "rosetta"   (x86_64-linux only)
                NAT NIC              (fixed-output derivations only)
                console -> CRLF-normalizing relay -> Nix build log
                       │
                       ▼
              /init mounts shares, runs run.sh, writes .nvb/exit-code,
              powers off; host propagates the exit code to Nix.
              Nix then scans references and registers the outputs.
```

There is no disk image and no rootfs to manage: the initramfs *is* the
root filesystem (in RAM), and everything the build actually needs — the
builder, bash, the entire input closure — is the host `/nix/store`, shared
in over virtiofs. Build outputs are written straight back into the host
store, so the VM leaves nothing behind when it powers off.

Everything Linux in the guest (kernel, modules, static busybox) comes from
the binary cache, so the builder bootstraps itself without already needing
a Linux builder.

`x86_64-linux` is handled by the same arm64 guest through Rosetta 2
(`VZLinuxRosettaDirectoryShare` + a `POCF` binfmt_misc registration, the
same mechanism as nixpkgs' `virtualisation.rosetta`).

## Requirements

- Apple Silicon Mac, macOS 13+ (x86_64 builds need Rosetta: `softwareupdate --install-rosetta`)
- Nix ≥ 2.32 (`external-builders` ships in 2.32; developed against 2.34)
- For the nix-darwin setup below, nothing else — the host CLI is compiled
  and entitlement-signed inside the Nix build. Building from source instead
  additionally needs the Swift toolchain (Xcode CLT, Swift 5.9+).

## Setup (nix-darwin)

Everything — the entitlement-signed host CLI and the guest kernel +
initramfs — is built by the flake; enabling the module is all that's
needed. Add the input and import the module:

```nix
{
  inputs.nix-vz-builder.url = "github:ChanningHe/nix-vz-builder";
  # ...
  imports = [ inputs.nix-vz-builder.darwinModules.default ];

  programs.nix-vz-builder.enable = true;
}
```

Then `darwin-rebuild switch` and build:

```sh
nix build nixpkgs#legacyPackages.aarch64-linux.hello
nix build nixpkgs#legacyPackages.x86_64-linux.hello
```

### Module options

```nix
programs.nix-vz-builder = {
  enable = true;

  # Guest vCPUs. Default 1. Raise for compile-heavy work — see Tuning.
  cpus = 1;

  # Guest RAM, per VM (bytes). Default 8 GiB.
  memoryBytes = 8 * 1024 * 1024 * 1024;

  # Keep kernel boot messages + diagnostics in the build log. Default false.
  debug = false;

  # Systems to handle. Default [ "aarch64-linux" "x86_64-linux" ].
  # systems = [ "aarch64-linux" "x86_64-linux" ];

  # Advanced — default to this flake's own packages; you normally don't
  # touch these:
  #   program   the entitlement-signed host CLI
  #   guestDir  the kernel + initramfs bundle
};
```

`cpus`, `memoryBytes`, and `debug` map directly to the `--cpus`,
`--memory-bytes`, and `--debug` flags below.

## Flags

All optional; env-var equivalents in parentheses. Flags override env vars.

| Flag | Default | Meaning |
|---|---|---|
| `--guest-dir` (`NVB_GUEST_DIR`) | — | directory with `Image` + `initramfs.cpio.gz` |
| `--cpus` (`NVB_CPUS`) | 1 | guest vCPUs (see Tuning) |
| `--memory-bytes` (`NVB_MEMORY_BYTES`) | 8 GiB | guest RAM, per VM |
| `--timeout` (`NVB_TIMEOUT`) | 0 (unlimited) | seconds before a hung guest is killed |
| `--debug` (`NVB_DEBUG=1`) | off | keep kernel boot messages and diagnostics in the build log |

### Tuning

`memoryBytes` is **per VM**; with `max-jobs > 1` the peak is multiplied by
the number of concurrent builds (Virtualization.framework allocates lazily,
which softens this but doesn't remove it).

For `cpus`, there's no universal best. Determinate's guidance that 1 vCPU
is fastest holds for I/O-bound builds, but compile-heavy work benefits from
more: a 181-crate Rust workspace built in ~1m35s at `cpus = 6` versus much
slower at 1. Pick per workload; the default stays at 1.

## Fixed-output derivations (network)

Fetchers (`fetchurl`, `cargoVendor`, etc.) need network. The VM gets a NAT
interface **only** for fixed-output derivations — detected from the build
request (`outputHash`, or `outputHash` inside `.attrs.json` for
structuredAttrs fetchers) — and DHCP-configures it in the guest. This
matches Nix's own sandbox, which likewise grants FODs network and verifies
the result by hash. Ordinary builds get no network, exactly as in a sandbox.

## Choosing between this and remote builders

If you also have ssh remote build machines configured (`nix.buildMachines`
/ `builders`), note that **Nix always prefers a matching remote machine
over an external builder** — external-builders are structurally a fallback
after every remote machine declines. So:

- A system claimed by no remote machine (e.g. `aarch64-linux` when your
  remotes are `x86_64-linux`) uses this VM automatically.
- A system a remote machine *does* claim goes remote. To force that build
  onto the local VM instead, stand the remotes down for the invocation:
  `nix build --option builders "" …`.

## Testing

```sh
just test          # or: ./tests/run-e2e.sh
```

Builds aarch64 + x86_64 fixtures in real VMs against a throwaway store, and
a deliberately failing fixture that asserts the exit code propagates and
the last log line before failure survives the console drain.

## Security model

The guest sees the whole host store read-write over virtiofs and runs the
build as root *inside the VM*. That root maps to the **host build user**
(`_nixbldN`), because virtiofs operations execute as the unprivileged
`nix-vz-builder` process and macOS enforces POSIX host-side: the store's
sticky bit blocks deleting/renaming others' paths, and registered paths are
root-owned read-only. The containment is therefore equivalent to a
`sandbox = false` local build, and stronger in some respects (separate
kernel; only the store and build dir are visible; network only for FODs).

This guarantee depends on **not running as root** — so the CLI refuses to
start with euid 0 rather than silently widening the boundary.

## Limitations

- **Whole-store sharing**: the guest sees the entire host store
  read-write, like `sandbox = false`. Host POSIX permissions are the
  boundary (see Security model).
- **Builds run as root inside the guest** (the VM is the sandbox).
  Derivations that behave differently as root may diverge.
- Derivations with non-empty `requiredSystemFeatures` are not dispatched to
  external builders by Nix (upstream behaviour, same as Determinate).
- `recursive-nix` is rejected by the external-builders protocol itself.

## Building from source

Only needed for development, or to install without nix-darwin. Uses
[`just`](https://github.com/casey/just) and the Swift toolchain (Xcode CLT,
Swift 5.9+):

```sh
just build              # swift build + codesign with the virtualization entitlement
just guest              # nix build .#guest -> result-guest (kernel + initramfs)
sudo just install       # installs to /usr/local/bin/nix-vz-builder
```

Then point the daemon's `/etc/nix/nix.conf` at it (`external-builders` is a
privileged setting — it must live in the daemon config, not a client flag):

```
extra-experimental-features = external-builders
external-builders = [{"systems":["aarch64-linux","x86_64-linux"],"program":"/usr/local/bin/nix-vz-builder","args":["--guest-dir","/path/to/result-guest"]}]
```

`result-guest` is a GC root — don't let `nix-collect-garbage` reap it.

## Protocol notes (`build.json`, version 1)

Validated against Nix 2.34: Nix passes the JSON path as the final argv; the
builder must print `\x02\n` once the environment is up, materialize each
`outputs` path under `realStoreDir`, and exit 0 — reference scanning and
store registration stay in Nix. See `tests/spike/fake-builder.sh` for a
minimal conforming implementation.

## License

MIT — see [LICENSE](LICENSE). This project's own code does not link against
Nix or any GPL component; the guest kernel and busybox are separate works
pulled from nixpkgs and only bundled into the initramfs at runtime.
