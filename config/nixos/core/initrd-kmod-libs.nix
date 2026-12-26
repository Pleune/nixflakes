# Workaround for the nixpkgs 2026-12 initrd regression.
#
# kmod 34.2 (the initrd's `insmod`) gained shared NEEDED entries for libz.so.1, libzstd.so.1 and
# liblzma.so.5 (RUNPATH into their store dirs), but the systemd stage-1 initrd contents collector
# does not pull those libraries into the initrd's /nix/store.  Loading *any* module from the
# xz-compressed kernel closure then fails:
#
#     insmod: error while loading shared libraries: libz.so.1
#
# which kills the virtiofs store mount in every qemu VM test and the make-disk-image installer VM
# behind buildvm's seed image ("mount: mounting store on /fs/nix/store failed: No such device",
# init killed, guest panics).  Force the three library dirs into the initrd store so the RUNPATHs
# resolve.  Remove this once upstream includes kmod's runtime deps in stage-1.
{ pkgs, ... }:
{
  boot.initrd.systemd.storePaths = [
    "${pkgs.zlib}/lib"
    "${pkgs.zstd}/lib"
    "${pkgs.xz}/lib"
  ];
}
