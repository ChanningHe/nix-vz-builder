# Builds the guest initramfs on the macOS host. Every Linux artifact that
# goes in (static busybox and GNU cp, kernel modules) comes from the binary
# cache, so no Linux builder is needed to bootstrap the builder itself.
{ lib
, runCommand
, cpio
, xz
, busyboxStatic
, coreutilsStatic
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
  nativeBuildInputs = [ cpio xz ];
} ''
  root=$PWD/root
  mkdir -p $root/bin $root/dev $root/proc $root/sys $root/tmp $root/etc \
           $root/lib/modules $root/nix/store $root/nvb/top $root/nvb/store \
           $root/nvb/local $root/nvb/bin $root/build $root/root $root/run

  cp ${busyboxStatic}/bin/busybox $root/bin/busybox
  for applet in sh env; do
    ln -s busybox $root/bin/$applet
  done
  # Only init uses it, to copy outputs out keeping their holes (busybox cp
  # cannot); /nvb is root-only at run time.
  cp ${coreutilsStatic}/bin/cp $root/nvb/bin/cp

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
