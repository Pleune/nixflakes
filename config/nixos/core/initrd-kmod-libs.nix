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
    # zstd 1.6 ships no `lib` output (outputs = bin/dev/out/doc/man; default =
    # bin), so `${pkgs.zstd}/lib` is a dangling path and make-initrd-ng dies on
    # it ("failed to get symlink metadata").  libzstd.so.1 lives in `out`; the
    # fallback keeps this correct if a future zstd re-adds a lib output.
    "${pkgs.zstd.out or pkgs.zstd}/lib"
    "${pkgs.xz}/lib"
  ];
}
