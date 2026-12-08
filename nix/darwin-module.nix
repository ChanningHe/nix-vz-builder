# nix-darwin module: wires nix-vz-builder into the daemon's nix.conf.
# Both the host CLI (built and entitlement-signed by nix) and the guest
# kernel/initramfs default to this flake's packages, so enabling the
# module is all that's needed.
{ hostCli, guest }:
{ config, lib, ... }:

let
  cfg = config.programs.nix-vz-builder;
  externalBuilders = builtins.toJSON [{
    inherit (cfg) systems program;
    args = [
      "--guest-dir" "${cfg.guestDir}"
      "--cpus" (toString cfg.cpus)
      "--memory-bytes" (toString cfg.memoryBytes)
      "--scratch-bytes" (toString cfg.scratchBytes)
    ]
      ++ lib.optional cfg.debug "--debug";
  }];
in
{
  options.programs.nix-vz-builder = {
    enable = lib.mkEnableOption "the native Linux builder VM";

    program = lib.mkOption {
      type = lib.types.str;
      default = "${hostCli}/bin/nix-vz-builder";
      defaultText = "the flake's host-cli package";
      description = "Path to the entitlement-signed nix-vz-builder binary.";
    };

    systems = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "aarch64-linux" "x86_64-linux" ];
      description = "Systems realised by the builder VM.";
    };

    guestDir = lib.mkOption {
      type = lib.types.path;
      default = guest;
      defaultText = "the flake's guest package";
      description = "Directory containing the guest Image and initramfs.cpio.gz.";
    };

    cpus = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "vCPU count of each build VM; NIX_BUILD_CORES is capped at it.";
    };

    memoryBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8 * 1024 * 1024 * 1024;
      description = "Guest memory in bytes.";
    };

    scratchBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 32 * 1024 * 1024 * 1024;
      description = ''
        Size limit in bytes of the guest's local disk, which holds the build
        directory and the new outputs until they are copied to the store. It
        is backed by a sparse file in the build's temporary directory that
        only takes the space actually written. Builds needing more fail
        with ENOSPC. At least 64 MiB; rounded up to a whole MiB.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Keep kernel boot messages in build logs.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = config.nix.enable;
      message = ''
        programs.nix-vz-builder configures Nix through nix.settings, which
        has no effect with nix.enable = false. Add these lines to your Nix
        configuration by hand instead:
          extra-experimental-features = external-builders
          external-builders = ${externalBuilders}
      '';
    }];

    nix.settings = {
      extra-experimental-features = [ "external-builders" ];
      external-builders = externalBuilders;
    };
  };
}
