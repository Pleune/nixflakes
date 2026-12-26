{ testers, pkgs, lib, specialArgsFor }:
let
  mk = import ./lib.nix { inherit testers pkgs lib; };

  # Throwaway self-signed pair standing in for production TLS material.
  cert = pkgs.runCommand "acceptance-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem \
      -days 365 -nodes -subj "/CN=acceptance.test"
    mkdir -p $out && cp key.pem cert.pem $out/
  '';

  # LAN + public names resolve to loopback so configs parse.
  lan = [
    "127.0.0.1"
    "pleunetowne.com"
    "git.pleunetowne.com"
    "cloud.pleunetowne.com"
    "paperless.pleunetowne.com"
    "immich.home.pleunetowne.com"
    "matrix.pleunetowne.com"
    "home.pleunetowne.com"
    "nas.home"
  ];
in
{
  git = mk {
    name = "git";
    platform = "git";
    specialArgs = specialArgsFor "git";
    fixtures = {
      "PT-Git.key" = builtins.readFile "${cert}/key.pem";
      "PT-Git.crt" = builtins.readFile "${cert}/cert.pem";
      "smtpuser" = "test-smtp-user";
      "smtppasswd" = "test-smtp-password";
    };
    checks = {
      units = [ "forgejo.service" ];
      beforeUnits = [ "forgejo.service" ];
      urls = [
        {
          id = "home";
          host = "git.pleunetowne.com";
          port = 3000;
          scheme = "https";
          path = "/";
          accept = "^(200|302)";
          string = "Forgejo";
        }
      ];
      hosts = { inherit lan; };
    };
  };

  jellyfin = mk {
    name = "jellyfin";
    platform = "jellyfin";
    specialArgs = specialArgsFor "jellyfin";
    fixtures = { };
    checks = {
      units = [ "jellyfin.service" ];
      urls = [
        {
          id = "web";
          host = "jellyfin.test";
          port = 8096;
          scheme = "http";
          path = "/";
          accept = "^200";
          string = "Jellyfin";
        }
      ];
      hosts = { inherit lan; };
    };
  };
}
