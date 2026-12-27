{ testers, pkgs, lib, specialArgsFor }:
let
  mk = import ./lib.nix { inherit testers pkgs lib; };

  # Throwaway self-signed pair standing in for production TLS material.
  cert = pkgs.runCommand "acceptance-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem \
      -days 365 -nodes -subj "/CN=acceptance.test"
    mkdir -p $out && cp key.pem cert.pem $out/
  '';
  certKey = builtins.readFile "${cert}/key.pem";
  certCrt = builtins.readFile "${cert}/cert.pem";

  # LAN + public names resolve to loopback so configs parse.
  lan = [
    "127.0.0.1"
    "pleunetowne.com"
    "git.pleunetowne.com"
    "cloud.pleunetowne.com"
    "paperless.pleunetowne.com"
    "notes.pleunetowne.com"
    "immich.home.pleunetowne.com"
    "matrix.pleunetowne.com"
    "home.pleunetowne.com"
    "nas.home"
  ];

  # nginx-fronted platforms: TLS certs land as age-secret fixtures, and the
  # public name is pinned to loopback by --resolve in the URL check.
  tlsCerts = certs: { "ssl.key" = certKey; "ssl.crt" = certCrt; } // certs;
in
{
  git = mk {
    name = "git";
    platform = "git";
    specialArgs = specialArgsFor "git";
    fixtures = {
      "PT-Git.key" = certKey;
      "PT-Git.crt" = certCrt;
      "smtpuser" = "test-smtp-user";
      "smtppasswd" = "test-smtp-password";
    };
    checks = {
      units = [ "forgejo.service" ];
      urls = [
        {
          id = "home";
          host = "git.pleunetowne.com";
          hostPort = 9100;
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
          hostPort = 9110;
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

  notes = mk {
    name = "notes";
    platform = "notes";
    specialArgs = specialArgsFor "notes";
    fixtures = tlsCerts { };
    checks = {
      units = [ "nginx.service" "trilium-server.service" ];
      urls = [
        {
          id = "web";
          host = "notes.pleunetowne.com";
          hostPort = 9120;
          port = 443;
          scheme = "https";
          path = "/";
          accept = "^(200|302)";
          string = "Trilium";
        }
      ];
      hosts = { inherit lan; };
    };
  };

  paperless = mk {
    name = "paperless";
    platform = "paperless";
    specialArgs = specialArgsFor "paperless";
    fixtures = tlsCerts { "paperless-admin-pass" = "acceptance-test-password"; };
    checks = {
      # Per-component units from the paperless module; first boot runs
      # django migrations in paperless-web's ExecStartPre.
      units = [ "nginx.service" "paperless-web.service" "paperless-consumer.service" ];
      urls = [
        {
          id = "web";
          host = "paperless.pleunetowne.com";
          hostPort = 9130;
          port = 443;
          scheme = "https";
          path = "/";
          accept = "^(200|302)";
        }
      ];
      hosts = { inherit lan; };
    };
  };

  matrix = mk {
    name = "matrix";
    platform = "matrix";
    specialArgs = specialArgsFor "matrix";
    fixtures = tlsCerts { "matrix_registration.env" = "TUWUNEL_REGISTRATION__TOKEN=acceptance-test-token"; };
    checks = {
      units = [ "nginx.service" "tuwunel.service" ];
      urls = [
        {
          # Well-known client config is static JSON — proves nginx answers and
          # the federation contract is intact without needing a live homeserver.
          id = "wellknown";
          host = "matrix.pleunetowne.com";
          hostPort = 9140;
          port = 443;
          scheme = "https";
          path = "/.well-known/matrix/client";
          accept = "^200";
          string = "m.homeserver";
        }
      ];
      hosts = { inherit lan; };
    };
  };

  nextcloud = mk {
    name = "nextcloud";
    platform = "nextcloud";
    specialArgs = specialArgsFor "nextcloud";
    fixtures = tlsCerts { "nextcloud-admin-pass" = "acceptance-test-password"; };
    checks = {
      units = [ "nginx.service" "phpfpm-nextcloud.service" ];
      urls = [
        {
          id = "web";
          host = "cloud.pleunetowne.com";
          hostPort = 9150;
          port = 443;
          scheme = "https";
          path = "/";
          accept = "^(200|302)";
          string = "Nextcloud";
        }
      ];
      hosts = { inherit lan; };
      memory = 4096;
    };
  };

  immich = mk {
    name = "immich";
    platform = "immich";
    specialArgs = specialArgsFor "immich";
    fixtures = {
      "PT-Immich.key" = certKey;
      "PT-Immich.crt" = certCrt;
    };
    checks = {
      units = [ "nginx.service" "immich-server.service" ];
      # The platform expects an EnvironmentFile the module does not create.
      # Immich validates IMMICH_ENV strictly (development|testing|production);
      # it is set here at all only because the env file must exist (secretsFile).
      files = { "/var/lib/immich/env" = "IMMICH_ENV=production\n"; };
      urls = [
        {
          id = "web";
          host = "immich.home.pleunetowne.com";
          hostPort = 9160;
          port = 443;
          scheme = "https";
          path = "/";
          accept = "^(200|302)";
          string = "mmich";
          # First boot runs Postgres init + the full immich migration set before
          # the node server binds; nginx proxies 502 until then.
          timeout = 300;
        }
      ];
      hosts = { inherit lan; };
      memory = 4096;
    };
  };
}
