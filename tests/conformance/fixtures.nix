# Derivations built by tests/run-e2e.sh. None of them is in any binary cache,
# so every one is a real VM build.
{ aarch64Pkgs, x86_64Pkgs }:
let
  # Every byte class that shell quoting or env(1) could mangle.
  roundtrip = "single ' double \" back ` dollar $HOME brace \${x} backslash \\ tab \t newline\n  spaces  utf8 é 日本 trailing\n";
  passed = "passed as a file\n";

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
    passAsFile = [ "nvbPassed" ];
    nvbPassed = passed;
    NVB_PASSED_EXPECTED = passed;
    # The tree after the probes is what run-e2e.sh checks for output
    # integrity in the host store.
    args = [ "-c" ''
      mkdir "$out"
      NVB_BUILDER_ARGV0=$0 python3 ${./probe.py}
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

  # Executable, but a text file without "#!": execve() fails with ENOEXEC.
  noShebang = plain aarch64Pkgs "nvb-e2e-no-shebang-file" {
    args = [ "-c" "echo 'echo ran as a script > $out' > $out; chmod 555 $out" ];
  };

  featureReject = structured: plain aarch64Pkgs "nvb-e2e-feature-reject${if structured then "-structured" else ""}" {
    requiredSystemFeatures = [ "kvm" ];
    __structuredAttrs = structured;
    args = [ "-c" "echo reached the guest; exit 1" ];
  };
in
{
  e2e-conformance = conformance aarch64Pkgs "aarch64" "";
  e2e-conformance-x86 = conformance x86_64Pkgs "x86_64" "identity xattr-hidden setuid-chmod cp-no-preserve@out arch";

  # Ends with a program whose files the kernel releases a moment after it
  # exits: what the quiet-shutdown check needs to catch a guest that powers
  # off too early.
  e2e-late-release = plain aarch64Pkgs "nvb-e2e-late-release" {
    args = [ "-c" "echo hi > $out; ${aarch64Pkgs.sops}/bin/sops --version" ];
  };

  e2e-plain-file = plain aarch64Pkgs "nvb-e2e-plain-file" {
    args = [ "-c" "echo hi > $out" ];
  };

  e2e-multi-output = plain aarch64Pkgs "nvb-e2e-multi-output" {
    outputs = [ "out" "dev" ];
    args = [ "-c" "echo out > $out; echo dev > $dev" ];
  };

  # Gets a NIC and a DHCP lease like any fetcher, but produces its content
  # locally, so it needs no Internet access. Fails unless it has what Nix's
  # sandbox gives a fetcher: an uplink, a resolver, TLS roots and service
  # names.
  e2e-offline-fod = plain aarch64Pkgs "nvb-e2e-offline-fod" {
    PATH = aarch64Pkgs.lib.makeBinPath [ aarch64Pkgs.coreutils aarch64Pkgs.python3 ];
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = builtins.hashString "sha256" "offline fod\n";
    args = [ "-c" ''
      fail() { echo "offline-fod: $*" >&2; exit 1; }
      default_route=
      while read -r _ dest _; do
        [ "$dest" = 00000000 ] && default_route=1
      done < /proc/net/route
      [ -n "$default_route" ] || fail "no default route"
      resolv=$(cat /etc/resolv.conf 2>/dev/null)
      [[ $resolv == *nameserver* ]] || fail "no nameserver in /etc/resolv.conf"
      for f in /etc/ssl/certs/ca-certificates.crt /etc/services /etc/nsswitch.conf; do
        [ -s "$f" ] || fail "$f missing or empty"
      done
      python3 -c 'import socket; socket.getaddrinfo("localhost", "https")' \
        || fail "getaddrinfo(localhost, https) failed"
      echo 'offline fod' > $out
    '' ];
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

  # Names that differ only in Unicode normalization are two entries in the
  # guest but one on APFS.
  e2e-copy-collision = plain aarch64Pkgs "nvb-e2e-copy-collision" {
    args = [ "-c" ''
      mkdir "$out"
      echo nfc > "$out"/$'caf\xc3\xa9'
      echo nfd > "$out"/$'cafe\xcc\x81'
    '' ];
  };

  # The host share refuses names that are not valid UTF-8 (in bad). cp still
  # copies out and leaves its directories with the build's modes on the
  # host, so cleaning up the partial copy has to restore the owner's rwx.
  e2e-copy-non-utf8 = plain aarch64Pkgs "nvb-e2e-copy-non-utf8" {
    outputs = [ "out" "bad" ];
    args = [ "-c" ''
      mkdir "$out" "$out"/ro "$out"/noexec "$out"/closed "$bad"
      for d in ro noexec closed; do echo ok > "$out/$d"/f; done
      chmod 555 "$out"/ro
      chmod 644 "$out"/noexec
      chmod 0 "$out"/closed
      echo bad > "$bad"/$'bad\xffname'
    '' ];
  };

  # 256 MiB long, one byte of data.
  e2e-sparse-output = plain aarch64Pkgs "nvb-e2e-sparse-output" {
    args = [ "-c" ''
      mkdir "$out"
      printf x > "$out"/sparse
      truncate -s 256M "$out"/sparse
    '' ];
  };

  e2e-symlink-output = plain aarch64Pkgs "nvb-e2e-symlink-output" {
    args = [ "-c" "ln -s /dev/null $out" ];
  };

  # With structured attrs nothing but .attrs.json and .attrs.sh carries the
  # derivation to the builder; both are in the host build dir.
  e2e-structured-attrs = plain aarch64Pkgs "nvb-e2e-structured-attrs" {
    __structuredAttrs = true;
    nvbMarker = "from .attrs.json";
    args = [ "-c" ''
      exec ${aarch64Pkgs.python3}/bin/python3 -c '
      import json, os
      with open(os.environ["NIX_ATTRS_JSON_FILE"]) as f:
          attrs = json.load(f)
      marker = attrs.get("nvbMarker")
      if marker != "from .attrs.json":
          raise SystemExit(f"nvbMarker in .attrs.json is {marker!r}")
      with open(attrs["outputs"]["out"], "w") as f:
          f.write("structured attrs ok\n")
      '
    '' ];
  };

  # Nix fails a build whose builder the kernel cannot execute; a shell
  # would run it as a script.
  e2e-no-shebang-builder = derivation {
    name = "nvb-e2e-no-shebang-builder";
    system = "aarch64-linux";
    builder = "${noShebang}";
  };

  # A builder that is no shell writes down its environment exactly as it
  # got it.
  e2e-builder-env = derivation {
    name = "nvb-e2e-builder-env";
    system = "aarch64-linux";
    builder = "${aarch64Pkgs.pkgsStatic.busybox}/bin/busybox";
    args = [ "cp" "/proc/self/environ" (placeholder "out") ];
    nvbRoundtrip = roundtrip;
    "nvb-not-an-identifier" = "dashed";
    nvbEmpty = "";
  };

  # Extended attributes the build sets must not reach the host store, where
  # later builds could read them. seccomp stops the xattr system calls but
  # not io_uring, so only the copy-out stands in the way. The content is
  # unique so that store optimisation cannot swap the file for a link to
  # another one.
  e2e-output-xattr = plain aarch64Pkgs "nvb-e2e-output-xattr" {
    PATH = aarch64Pkgs.lib.makeBinPath [ aarch64Pkgs.coreutils aarch64Pkgs.python3 ];
    args = [ "-c" ''
      mkdir "$out"
      echo "carries user.nvb, set through io_uring" > "$out"/f
      python3 ${./io_uring_setxattr.py} "$out"/f user.nvb leak
    '' ];
  };

  e2e-feature-reject = featureReject false;
  e2e-feature-reject-structured = featureReject true;
}
