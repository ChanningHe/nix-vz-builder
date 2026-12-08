# Builds the guest initramfs on the macOS host. Every Linux artifact that
# goes in (static busybox, musl coreutils, glibc setpriv, kernel modules)
# comes from the binary cache, so no Linux builder is needed to bootstrap
# the builder itself.
{ lib
, runCommand
, cpio
, xz
, patchelf
, busyboxStatic
, muslPkgs
, glibcPkgs
, kernelModules
}:

let
  # Only these modules are =m in the nixpkgs aarch64 kernel; everything else
  # we need (virtio_pci, virtio_console, virtio_blk, virtio_net, binfmt_misc,
  # tmpfs, swap) is builtin. insmod order matters: fuse before virtiofs.
  modules = [
    "kernel/fs/fuse/fuse.ko.xz"
    "kernel/fs/fuse/virtiofs.ko.xz"
    "kernel/fs/overlayfs/overlay.ko.xz"
  ];

  # The builder's seccomp filter (aarch64 numbers), as struct sock_filter
  # rows: code jt jf k. It is a superset of Nix's Linux sandbox, which
  # rejects the get/set xattr calls with ENOTSUP and setuid/setgid chmods
  # with EPERM: here the store files carry the host's attributes, so
  # listing and removing are hidden too.
  load = 32; # BPF_LD | BPF_W | BPF_ABS
  jeq = 21;
  jge = 53;
  jgt = 37;
  jset = 69;
  ret = 6;
  killProcess = 2147483648;
  allow = 2147418112;
  errno = e: 327680 + e;
  # Syscalls lo..hi return action; the rest fall through to the next row.
  range = lo: hi: action: [
    [ jge 0 2 lo ]
    [ jgt 1 0 hi ]
    [ ret 0 0 action ]
  ];
  seccompFilter = [
    [ load 0 0 4 ] # seccomp_data.arch
    [ jeq 1 0 3221225655 ] # AUDIT_ARCH_AARCH64, which Rosetta processes are too
    [ ret 0 0 killProcess ]
    [ load 0 0 0 ] # seccomp_data.nr
  ]
  ++ range 11 13 (errno 0) # listxattr, llistxattr, flistxattr: an empty list, as on Linux
  ++ range 5 16 (errno 95) # the get, set and remove xattr calls: ENOTSUP
  ++ range 463 466 (errno 38) # setxattrat .. removexattrat: ENOSYS, callers fall back to the above
  ++ [
    # A mode's low 32 bits are seccomp_data.args[i] at 16 + 8 * i; the
    # kernel uses only its low 16.
    [ jeq 0 2 52 ] # fchmod: mode is args[1]
    [ load 0 0 24 ]
    [ jeq 3 3 0 ] # to the mode test
    [ jeq 1 0 53 ] # fchmodat
    [ jeq 0 3 452 ] # fchmodat2: mode is args[2]
    [ load 0 0 32 ]
    [ jset 0 1 3072 ] # S_ISUID | S_ISGID: EPERM
    [ ret 0 0 (errno 1) ]
    [ ret 0 0 allow ]
  ];
  littleEndian = width: n:
    if width == 0 then [ ] else [ (lib.mod n 256) ] ++ littleEndian (width - 1) (n / 256);
  inRange = n: bound: 0 <= n && n < bound;
  rowBytes = row:
    let
      code = lib.elemAt row 0;
      jt = lib.elemAt row 1;
      jf = lib.elemAt row 2;
      k = lib.elemAt row 3;
    in
    assert lib.assertMsg
      (inRange code 65536 && inRange jt 256 && inRange jf 256 && inRange k 4294967296)
      "seccomp filter row [ ${toString row} ] does not fit struct sock_filter";
    littleEndian 2 code ++ [ jt jf ] ++ littleEndian 4 k;
  # printf escapes, one \xNN per byte.
  seccompBytes = lib.concatMapStrings
    (b: "\\x" + lib.fixedWidthString 2 "0" (lib.toHexString b))
    (lib.concatMap rowBytes seccompFilter);
in
runCommand "nvb-initramfs"
{
  nativeBuildInputs = [ cpio xz patchelf ];
} ''
  root=$PWD/root
  mkdir -p $root/bin $root/dev $root/proc $root/sys $root/tmp $root/etc \
           $root/lib/modules $root/nix/store $root/nvb/top $root/nvb/store \
           $root/nvb/local $root/nvb/bin $root/build $root/root $root/run

  cp ${busyboxStatic}/bin/busybox $root/bin/busybox
  ln -s busybox $root/bin/sh
  # GNU coreutils, one binary dispatching on its name, for what busybox
  # lacks: env sets the builder's argv[0] (-a), cp keeps holes and drops
  # xattrs when init copies outputs out. Only init uses cp, so it sits in
  # /nvb, which is root-only at run time.
  #
  # The musl build, because Hydra always has it (the musl bootstrap gates
  # the unstable channels) while nothing builds pkgsStatic.coreutils; and
  # not the glibc one, whose execvp runs a file the kernel rejects with
  # ENOEXEC as a shell script. It is dynamic, so it is started through its
  # loader from a private directory: at the standard loader path, unpatched
  # musl programs would run here but not in the Nix sandbox.
  tools=$root/lib/nvb
  mkdir -p $tools
  cp -L ${muslPkgs.coreutils}/bin/coreutils $tools/coreutils
  cp -L ${muslPkgs.musl}/lib/ld-musl-aarch64.so.1 $tools/ld-musl-aarch64.so.1
  cp -L ${lib.getLib muslPkgs.gmp}/lib/libgmp.so.10 $tools/libgmp.so.10
  cp -L ${lib.getLib muslPkgs.acl}/lib/libacl.so.1 $tools/libacl.so.1
  cp -L ${lib.getLib muslPkgs.attr}/lib/libattr.so.1 $tools/libattr.so.1
  chmod 0755 $tools/*
  # Nothing may be loaded from outside this directory: the store paths in
  # the binary's RUNPATH exist in the guest only until the host collects
  # them. A library coreutils needs and the list above lacks must fail
  # this build, not a later one.
  patchelf --remove-rpath $tools/coreutils $tools/lib*.so.*
  needed=$(patchelf --print-needed $tools/coreutils | LC_ALL=C sort | tr '\n' ' ')
  if [ "$needed" != "libacl.so.1 libattr.so.1 libc.so libgmp.so.10 " ]; then
    echo "coreutils needs '$needed'; update the libraries copied to /lib/nvb" >&2
    exit 1
  fi
  cat > $tools/run <<'EOF2'
#!/bin/sh
exec /lib/nvb/ld-musl-aarch64.so.1 --library-path /lib/nvb /lib/nvb/coreutils --coreutils-prog="''${0##*/}" "$@"
EOF2
  chmod 0755 $tools/run
  ln -s /lib/nvb/run $root/bin/env
  ln -s /lib/nvb/run $root/nvb/bin/cp

  # util-linux setpriv starts the builder: it drops to nixbld and installs
  # the seccomp filter in one step. The glibc build, because Hydra builds
  # no musl or static util-linux. Started through its loader like
  # coreutils, from /nvb: only init uses it.
  glibcDir=$root/nvb/glibc
  mkdir -p $glibcDir
  cp -L ${lib.getBin glibcPkgs.util-linux}/bin/setpriv $glibcDir/setpriv
  cp -L ${lib.getLib glibcPkgs.libcap_ng}/lib/libcap-ng.so.0 $glibcDir/libcap-ng.so.0
  cp -L ${glibcPkgs.glibc}/lib/libc.so.6 $glibcDir/libc.so.6
  cp -L ${glibcPkgs.glibc}/lib/ld-linux-aarch64.so.1 $glibcDir/ld-linux-aarch64.so.1
  chmod 0755 $glibcDir/*
  patchelf --remove-rpath $glibcDir/setpriv $glibcDir/libcap-ng.so.0
  needed=$(for f in setpriv libcap-ng.so.0 libc.so.6; do patchelf --print-needed $glibcDir/$f; done \
    | LC_ALL=C sort -u | tr '\n' ' ')
  if [ "$needed" != "ld-linux-aarch64.so.1 libc.so.6 libcap-ng.so.0 " ]; then
    echo "setpriv and its libraries need '$needed'; update the libraries copied to /nvb/glibc" >&2
    exit 1
  fi

  printf '${seccompBytes}' > $root/nvb/seccomp.bpf
  if [ "$(wc -c < $root/nvb/seccomp.bpf)" -ne ${toString (8 * builtins.length seccompFilter)} ]; then
    echo "printf wrote a seccomp filter of the wrong size" >&2
    exit 1
  fi

  kver=$(ls ${kernelModules}/lib/modules)
  ${lib.concatMapStringsSep "\n" (m: ''
    xz -dc "${kernelModules}/lib/modules/$kver/${m}" \
      > "$root/lib/modules/$(basename ${m} .xz)"
  '') modules}

  cp ${../guest/init} $root/init
  chmod +x $root/init
  cp ${../guest/udhcpc.script} $root/etc/udhcpc.script
  chmod +x $root/etc/udhcpc.script

  printf 'root:x:0:0:root:/root:/bin/sh\nnixbld:x:1000:100:nixbld:/build:/bin/sh\nnobody:x:65534:65534:nobody:/:/bin/sh\n' > $root/etc/passwd
  printf 'root:x:0:\nnixbld:x:100:\nnogroup:x:65534:\n' > $root/etc/group
  printf '127.0.0.1 localhost\n::1 localhost\n' > $root/etc/hosts

  # Reproducible archive: normalize mtimes, sort entries (filesystem order
  # is not stable), and strip gzip's embedded timestamp (-n). Otherwise the
  # guest hash drifts on every rebuild, churning the daemon's nix.conf.
  find $root -exec touch -h -d @1 {} +
  (cd $root && find . -print0 | LC_ALL=C sort -z \
    | cpio -0 -o -H newc -R +0:+0 --renumber-inodes --quiet | gzip -9n) > $out
''
