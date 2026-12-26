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
let
  # This era of nixpkgs puts binaries and libraries in separate outputs and the
  # default output is often `bin` (zstd 1.6, xz 5.8), so `${pkg}/lib` dangles
  # and make-initrd-ng dies ("failed to get symlink metadata").  Pick whichever
  # output actually carries the shared libraries.
  libDir = p: "${p.lib or p.out or p}/lib";
in
{
  boot.initrd.systemd.storePaths = [
    (libDir pkgs.zlib)
    (libDir pkgs.zstd)
    (libDir pkgs.xz)
  ];

  # storePaths alone is not enough: `insmod`'s RUNPATH points at kmod's own lib dir only,
  # so ld.so cannot resolve libz/libzstd/liblzma even though the dirs exist under /nix/store
  # inside the initrd.  Export the search path via the initrd systemd manager environment so
  # udevd and its modprobe@ helpers inherit it.
  boot.initrd.systemd.managerEnvironment.LD_LIBRARY_PATH =
    pkgs.lib.concatStringsSep ":" (map libDir [ pkgs.zlib pkgs.zstd pkgs.xz ]);
}
