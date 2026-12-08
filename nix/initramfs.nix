# Builds the guest initramfs on the macOS host. Every Linux artifact that
# goes in (static busybox, musl coreutils, kernel modules) comes from the
# binary cache, so no Linux builder is needed to bootstrap the builder
# itself.
{ lib
, runCommand
, cpio
, xz
, patchelf
, busyboxStatic
, muslPkgs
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
