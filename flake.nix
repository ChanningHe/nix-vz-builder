{
  description = "Open-source native Linux builder for Nix on macOS, using Virtualization.framework via the external-builders experimental feature";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems f;
    in
    {
      packages = forAll (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          # Guest userspace and kernel are aarch64-linux, fetched from the
          # public binary cache; nothing here requires a Linux builder.
          linuxPkgs = nixpkgs.legacyPackages.aarch64-linux;
          mkE2EFixture = fixturePkgs: fixtureSystem: derivation {
            name = "nvb-e2e-fixture-${fixtureSystem}";
            system = fixtureSystem;
            builder = "${fixturePkgs.bash}/bin/bash";
            PATH = "${fixturePkgs.coreutils}/bin";
            args = [
              "-c"
              "set -e; uname -a; mkdir $out; uname -m > $out/arch; echo ok > $out/marker"
            ];
          };
        in
        rec {
          host-cli = pkgs.callPackage ./nix/host-cli.nix { };

          guest-initramfs = pkgs.callPackage ./nix/initramfs.nix {
            busyboxStatic = linuxPkgs.pkgsStatic.busybox;
            muslPkgs = linuxPkgs.pkgsMusl;
            glibcPkgs = linuxPkgs;
            kernelModules = linuxPkgs.linux.modules;
          };

          # Kernel image + initramfs bundled under one path, handed to the
          # host CLI via --guest-dir.
          guest = pkgs.runCommand "nvb-guest" { } ''
            mkdir -p $out
            ln -s ${linuxPkgs.linux}/Image $out/Image
            ln -s ${guest-initramfs} $out/initramfs.cpio.gz
          '';

          default = guest;

          # Derivations that are never in any binary cache, used by
          # tests/run-e2e.sh to force real VM builds.
          e2e-fixture = mkE2EFixture nixpkgs.legacyPackages.aarch64-linux "aarch64-linux";
          e2e-fixture-x86 = mkE2EFixture nixpkgs.legacyPackages.x86_64-linux "x86_64-linux";

          # Prints a marker, then exits 7. Verifies tail-log capture and
          # exit-code propagation for failed builds.
          e2e-fail = derivation {
            name = "nvb-e2e-fail";
            system = "aarch64-linux";
            builder = "${linuxPkgs.bash}/bin/bash";
            PATH = "${linuxPkgs.coreutils}/bin";
            args = [ "-c" "echo FINAL_LINE_BEFORE_FAILURE; exit 7" ];
          };
        } // import ./tests/conformance/fixtures.nix {
          aarch64Pkgs = linuxPkgs;
          x86_64Pkgs = nixpkgs.legacyPackages.x86_64-linux;
        });

      darwinModules.default = import ./nix/darwin-module.nix {
        hostCli = self.packages.aarch64-darwin.host-cli;
        guest = self.packages.aarch64-darwin.guest;
      };

      devShells = forAll (system:
        let pkgs = nixpkgs.legacyPackages.${system}; in
        {
          default = pkgs.mkShell {
            packages = [ pkgs.jq pkgs.just ];
          };
        });
    };
}
