# nix-darwin module: wires nix-vz-builder into the daemon's nix.conf.
# Both the host CLI (built and entitlement-signed by nix) and the guest
# kernel/initramfs default to this flake's packages, so enabling the
# module is all that's needed.
{ hostCli, guest }:
{ config, lib, ... }:

let
  cfg = config.programs.nix-vz-builder;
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
      default = 1;
      description = "vCPU count; more than one is often slower on Virtualization.framework.";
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
        with ENOSPC.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "Seconds after which a build VM is stopped and the build fails; 0 means no limit.";
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Keep kernel boot messages in build logs.";
    };
  };

  config = lib.mkIf cfg.enable {
    nix.settings = {
      extra-experimental-features = [ "external-builders" ];
      external-builders = builtins.toJSON [{
        inherit (cfg) systems program;
        args = [
          "--guest-dir" "${cfg.guestDir}"
          "--cpus" (toString cfg.cpus)
          "--memory-bytes" (toString cfg.memoryBytes)
          "--scratch-bytes" (toString cfg.scratchBytes)
          "--timeout" (toString cfg.timeout)
        ]
          ++ lib.optional cfg.debug "--debug";
      }];
    };
  };
}
