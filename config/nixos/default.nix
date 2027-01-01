{ ... }:
{
  imports = [
    ./core/agenix
    ./core/initrd-kmod-libs.nix
    ./core/lanzaboote
    ./core/nix
    ./core/printing
    ./core/terminal
    ./core/user
    ./network/mdns
    ./network/networkmanager
    ./network/ssl
    ./services/local-git
  ];

  # CPython 3.14's sphinx `doc` output fails to build upstream (missing
  # tools/static/search_scorer.js in the release tarball), and `doc` outputs
  # contribute nothing to the system environment anyway — pathsToLink never
  # links /share/doc. Drop them fleet-wide so system-path doesn't drag the
  # broken doc derivation into every host closure that has python3 installed.
  documentation.doc.enable = false;
}
