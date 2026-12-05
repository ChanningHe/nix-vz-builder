# Derivations built by tests/run-e2e.sh. None of them is in any binary cache,
# so every one is a real VM build.
#
# No derivation name or output path here may contain "kvm": the kvm-rejected
# check greps the log for a nix-vz-builder line mentioning kvm.
{ aarch64Pkgs, x86_64Pkgs }:
let
  # Every byte class that shell quoting or env(1) could mangle.
  roundtrip = "single ' double \" back ` dollar $HOME brace \${x} backslash \\ tab \t newline\n  spaces  utf8 é 日本 trailing\n";

  plain = pkgs: name: attrs: derivation ({
    inherit name;
    inherit (pkgs.stdenv.hostPlatform) system;
    builder = "${pkgs.bash}/bin/bash";
    PATH = "${pkgs.coreutils}/bin";
  } // attrs);

  conformance = pkgs: machine: only: plain pkgs "nvb-e2e-conformance-${machine}" {
    PATH = pkgs.lib.makeBinPath [ pkgs.coreutils pkgs.python3 pkgs.gnupatch ];
    NVB_PROBE_ONLY = only;
    NVB_EXPECT_MACHINE = machine;
    NVB_ROUNDTRIP = roundtrip;
    NVB_ROUNDTRIP_EXPECTED = builtins.toFile "nvb-roundtrip-expected" roundtrip;
    # The tree after the probes is what run-e2e.sh checks for output
    # integrity in the host store.
    args = [ "-c" ''
      mkdir "$out"
      python3 ${./probe.py}
      cd "$out"
      echo data > data
      ln data data-hardlink
      ln -s data link
      mkdir empty bin
      printf '#!/bin/sh\necho tool\n' > bin/tool
      chmod 0555 bin/tool
      echo unreadable > unreadable
      chmod 0 unreadable
    '' ];
  };

  featureReject = structured: plain aarch64Pkgs "nvb-e2e-feature-reject${if structured then "-structured" else ""}" {
    requiredSystemFeatures = [ "kvm" ];
    __structuredAttrs = structured;
    args = [ "-c" "echo reached the guest; exit 1" ];
  };
in
{
  e2e-conformance = conformance aarch64Pkgs "aarch64" "";
  e2e-conformance-x86 = conformance x86_64Pkgs "x86_64" "identity cp-no-preserve@out arch";

  e2e-plain-file = plain aarch64Pkgs "nvb-e2e-plain-file" {
    args = [ "-c" "echo hi > $out" ];
  };

  e2e-multi-output = plain aarch64Pkgs "nvb-e2e-multi-output" {
    outputs = [ "out" "dev" ];
    args = [ "-c" "echo out > $out; echo dev > $dev" ];
  };

  # Gets a NIC and a DHCP lease like any fetcher, but produces its content
  # locally, so it needs no Internet access.
  e2e-offline-fod = plain aarch64Pkgs "nvb-e2e-offline-fod" {
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = builtins.hashString "sha256" "offline fod\n";
    args = [ "-c" "echo 'offline fod' > $out" ];
  };

  # A process the builder leaves behind keeps swapping regular files with
  # symlinks to a file only root can read. If it outlived the builder, the
  # copy to the host store would race it: entries go missing and root-only
  # content lands in the output.
  e2e-leftover-process = plain aarch64Pkgs "nvb-e2e-leftover-process" {
    PATH = aarch64Pkgs.lib.makeBinPath [ aarch64Pkgs.coreutils aarch64Pkgs.python3 ];
    args = [ "-c" ''
      mkdir "$out"
      cd "$out"
      for i in $(seq 400); do
        echo benign > "f$i"
        ln -s /nvb/top/.nvb/run.sh "s$i"
      done
      python3 -c '
      import ctypes
      RENAME_EXCHANGE = 2
      AT_FDCWD = -100
      libc = ctypes.CDLL(None)
      while True:
          for i in range(1, 401):
              libc.renameat2(AT_FDCWD, b"f%d" % i, AT_FDCWD, b"s%d" % i, RENAME_EXCHANGE)
      ' &
      sleep 0.2
    '' ];
  };

  e2e-feature-reject = featureReject false;
  e2e-feature-reject-structured = featureReject true;
}
