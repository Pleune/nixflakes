{
  pkgs,
  config,
  modulesPath,
  private,
  ...
}:

let
  hostname = "matrix.pleunetowne.com";

  json = pkgs.formats.json { };

  # Client discovery, `GET /.well-known/matrix/client`: clients (and Element on load) read it to
  # learn the homeserver base URL.  Only `m.homeserver` is set; identity and turn stanzas would
  # join this same document once such services exist.
  # NOTE: the well-known key is the literal string "m.homeserver" (with dot),
  # not a nested path — an unquoted `m.homeserver.base_url =` attribute SPLITS
  # into nested JSON {"m":{"homeserver":…}}, which is not what the spec (and
  # every client) reads.  Quoting the key keeps it a single dotted name.
  clientWellKnown = json.generate "matrix-client-well-known.json" {
    "m.homeserver".base_url = "https://${hostname}";
  };

  # Federation delegation, `GET /.well-known/matrix/server`: remote servers resolve our server_name
  # to host:port through this file, so federation rides on 443 with the same certificate instead of
  # the legacy 8448 listener.  Other homeservers fetch it, not browsers, so it needs no CORS.
  serverWellKnown = json.generate "matrix-server-well-known.json" {
    m.server = "${hostname}:443";
  };
in
{
  imports = [
    "${modulesPath}/virtualisation/lxc-container.nix"
  ];

  nixpkgs.hostPlatform = {
    # gcc.arch = "alderlake";
    # gcc.tune = "alderlake";
    system = "x86_64-linux";
  };

  environment.systemPackages = with pkgs; [ vim ];
  nixpkgs.config.allowUnfree = true;

  networking = {
    dhcpcd.enable = false;
    useDHCP = false;
    useHostResolvConf = false;
    # HTTPS (443) carries both the client/federation API (/_matrix) and the web client below;
    # /.well-known/matrix/server delegates federation to 443, so 8448 stays closed.  forceSSL's
    # port-80 redirect is left unreachable too, as on the other web platforms: this deployment has
    # no plain-HTTP side.
    firewall.allowedTCPPorts = [ 443 ];
  };

  systemd.network = {
    enable = true;
    networks."50-eth0" = {
      matchConfig.Name = "eth0";
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = true;
      };
      linkConfig.RequiredForOnline = "routable";
    };
  };

  nixflakes.agenix.enable = true;
  age.secrets."ssl.key" = {
    file = "${private.secrets}/PT-Matrix.key";
    owner = config.services.nginx.user;
  };
  age.secrets."ssl.crt" = {
    file = "${private.secrets}/PT-Matrix.crt";
    owner = config.services.nginx.user;
  };
  # Registration is token-gated.  The file holds a single systemd env line:
  #   TUWUNEL_GLOBAL__REGISTRATION__TOKEN=<token>
  # which Tuwunel reads as `global.registration.token` (section__key naming).  It goes through
  # tuwunel's `environmentFile`, read by systemd as root before the service drops privileges --
  # the service runs with DynamicUser, so a `registration.token_file` aimed at a root-owned agenix
  # path would not be readable by the transient uid, and putting the token in `settings` instead
  # would write it into the world-readable `tuwunel.toml` in the Nix store.  The token must exist
  # before boot: tuwunel refuses to start with registration enabled and no token.
  age.secrets."matrix_registration.env" = {
    file = "${private.secrets}/matrix_registration.env.age";
  };

  services = {
    matrix-tuwunel = {
      # Tuwunel: the actively maintained Conduit fork (Rust, single binary, RocksDB -- sized for a
      # homelab container where Synapse's Python+Postgres footprint is overkill).
      enable = true;
      # nixpkgs' cargo setup hook always exports AWS_LC_SYS_USE_SYSTEM=1 and a JEMALLOC_OVERRIDE
      # aimed at a nonexistent sentinel (build-support/rust/hooks/cargo-setup-hook.sh), so a
      # hook-based package has to name those system libraries itself: nixpkgs' per-crate fixups for
      # them live in `defaultCrateOverrides`, which only the legacy buildRustCrate path consults.
      # matrix-tuwunel names neither, which shows up as two build panics -- aws-lc-sys (rustls'
      # provider behind tuwunel's `direct_tls`) aborting with "no system AWS-LC found", and the
      # jemalloc-sys fork aborting on the sentinel.  So supply AWS-LC through buildInputs
      # (pkg-config is already a native input) and turn off the package's own `enableJemalloc` and
      # `enableLdap` flags: a homelab homeserver needs neither the allocator tweak nor LDAP login,
      # and libldap would have carried the same missing-system-library problem.
      package = (pkgs.matrix-tuwunel.override {
        enableJemalloc = false;
        enableLdap = false;
      }).overrideAttrs (attrs: {
        buildInputs = attrs.buildInputs ++ [ pkgs.aws-lc ];
      });
      environmentFile = config.age.secrets."matrix_registration.env".path;
      settings = {
        global = {
          # Users register as @<name>:matrix.pleunetowne.com.
          server_name = hostname;
          # Loopback-only bind, matching the nginx proxy below; the module default would also try
          # to bind IPv6, which a container may not have.
          address = [ "127.0.0.1" ];
          # Token-gated registration (see the secret above); not open registration.
          allow_registration = true;
          # Media upload ceiling; nginx's client_max_body_size below must match.
          max_request_size = 20 * 1024 * 1024;
        };
      };
    };

    nginx = {
      enable = true;
      # X-Forwarded-* headers and current TLS defaults, as on platforms/immich.nix.  The timeout is
      # lifted far past the 60s default because /_matrix carries websocket sync and long-poll
      # requests that must not be cut short.
      recommendedProxySettings = true;
      recommendedTlsSettings = true;
      proxyTimeout = "3600s";
      virtualHosts.${hostname} = {
        forceSSL = true;
        sslCertificate = config.age.secrets."ssl.crt".path;
        sslCertificateKey = config.age.secrets."ssl.key".path;

        # Element Web, configured to default to this homeserver.  Serving the client on the same
        # FQDN as the homeserver is what Element's security notes warn against -- harmless here
        # because this host is the only homeserver the client ever talks to, and it keeps the whole
        # deployment on one DNS name and one certificate.  Element Desktop/X remain alternatives.
        root = pkgs.element-web.override {
          conf = {
            default_server_config = {
              ${hostname} = {
                base_url = "https://${hostname}";
              };
            };
            default_homeserver = hostname;
          };
        };

        extraConfig = ''
          client_max_body_size 20M;
        '';

        # Both discovery files are static JSON straight off the store, so nginx aliases them and
        # pins the content type.  The spec asks for CORS on `client` so apps hosted elsewhere can
        # discover the homeserver; `server` has no such requirement.
        locations."= /.well-known/matrix/client" = {
          alias = clientWellKnown;
          extraConfig = ''
            default_type application/json;
            add_header Access-Control-Allow-Origin "*";
          '';
        };
        locations."= /.well-known/matrix/server" = {
          alias = serverWellKnown;
          extraConfig = ''default_type application/json;'';
        };

        # Homeserver + federation API, websockets included.  Read the port from Tuwunel's own
        # settings rather than repeating its default.
        locations."/_matrix" = {
          proxyPass = "http://127.0.0.1:${toString (builtins.head config.services.matrix-tuwunel.settings.global.port)}";
          proxyWebsockets = true;
        };
      };
    };
  };

  nixflakes.makeUser = false;
  system.stateVersion = "25.11"; # Did you read the comment?
}
