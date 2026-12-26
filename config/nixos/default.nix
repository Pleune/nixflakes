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
}
