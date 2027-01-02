{
  modulesPath,
  pkgs,
  config,
  private,
  ...
}:
let
  jupyter = pkgs.python3.withPackages (
    ps: with ps; [
      ipywidgets
      jupyterlab
      nbconvert
    ]
  );

  # Honeypot bait for iocaine. These links are hidden from humans but sit in
  # the footer of every rendered page, so a crawler that follows them hands
  # iocaine a path it only ever recognizes as bait. The token has to match
  # `checks.generated-urls.identifiers` in platforms/jump.nix, because the
  # poisoned page is served by iocaine on the other host and there is no way
  # for Forgejo to ask it anything.
  honeypotToken = "guestbook-7c4b59dd";
  forgejoBait = pkgs.writeTextDir "templates/custom/extra_links_footer.tmpl" ''
    <a href="/${honeypotToken}/" class="tw-hidden">Guestbook</a>
    <a href="/cgi-bin/guestbook.pl" class="tw-hidden">Visitor log</a>
  '';

  # Anubis cannot terminate TLS itself (its listener is plain HTTP only), so
  # nginx holds the public port 3000 — the same port OPNsense's HAProxy
  # forwarder already targets, so the forwarder config does not change.
  anubisPort = 8923;
  forgejoPort = 3001;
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
  networking.firewall.allowedTCPPorts = [ config.services.nginx.defaultSSLListenPort ];

  networking = {
    dhcpcd.enable = false;
    useDHCP = false;
    useHostResolvConf = false;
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

  users.users.git = {
    home = config.services.forgejo.stateDir;
    useDefaultShell = true;
    group = config.services.forgejo.group;
    isSystemUser = true;
  };

  nixflakes.agenix.enable = true;
  # The cert/key used to be read by Forgejo's own TLS listener; nginx
  # terminates TLS now. The nginx master is NOT root — the unit runs as
  # User=services.nginx.user — so agenix must hand the cert/key to that user
  # (default mode 0600 means ownership is the only read path).
  age.secrets."PT-Git.key" = {
    file = "${private.secrets}/PT-Git.key";
    owner = config.services.nginx.user;
  };
  age.secrets."PT-Git.crt" = {
    file = "${private.secrets}/PT-Git.crt";
    owner = config.services.nginx.user;
  };
  age.secrets."smtpuser" = {
    file = "${private.secrets}/aws_smtp_user.txt";
    owner = config.services.forgejo.user;
  };
  age.secrets."smtppasswd" = {
    file = "${private.secrets}/aws_smtp_password.txt";
    owner = config.services.forgejo.user;
  };

  services.forgejo = {
    enable = true;
    user = "git";
    settings = {
      server = {
        DOMAIN = "git.pleunetowne.com";
        ROOT_URL = "https://git.pleunetowne.com";
        # Plain HTTP bound to loopback: nginx (:3000, TLS) fronts it through
        # the anubis PoW gate, so the firewall never exposes Forgejo itself.
        PROTOCOL = "http";
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = forgejoPort;
        SSH_PORT = 2223;
      };
      # Hermes mentions (@pleunetowne_lab in issue/PR comments) are delivered
      # by webhook to the ai gateway on the LAN
      # (http://ai.home.pleunetowne.com:8644/webhooks/forgejo).
      # Forgejo 17 replaced ALLOW_PRIVATE_ADDRESS with ALLOWED_HOST_LIST and
      # defaults it to "external", whose dialer refuses RFC1918 targets — the
      # task is queued but never attempted.  "private" re-enables LAN delivery.
      "webhook" = {
        ALLOWED_HOST_LIST = "external,private";
      };
      mailer = {
        ENABLED = true;
        FROM = "git@pleunetowne.com";
        PROTOCOL = "smtps";
        SMTP_ADDR = "email-smtp.us-east-2.amazonaws.com";
        SMTP_PORT = 2465;
      };
      "markup.jupyter" = {
        ENABLED = true;
        FILE_EXTENSIONS = ".ipynb";
        RENDER_COMMAND = "${jupyter}/bin/jupyter nbconvert --stdout --to html --template full";
        IS_INPUT_FILE = true;
      };
      actions.ENDLESS_TASK_TIMEOUT = "56h";
      session.COOKIE_SECURE = true;
      service = {
        REGISTER_EMAIL_CONFIRM = true;
        ENABLE_NOTIFY_MAIL = true;
        DISABLE_REGISTRATION = true;
      };
      # Bot crawlers hitting /archive/ links generate tarballs on the fly and
      # fill the disk with repo-archive cache (forgejo/forgejo#7011); refuse
      # the downloads entirely. Git and Nix flake fetches are unaffected.
      "repository".DISABLE_DOWNLOAD_SOURCE_ARCHIVES = true;
      # Allow users to fork repos so agent/tooling accounts can work in their
      # own forks and open cross-repo PRs instead of relying on AGit refs/for
      # force-push flows.
      "repository".ALLOW_FORKING = true;
      "repository.pull-request".DEFAULT_MERGE_STYLE = "rebase";
      "repository.upload".FILE_MAX_SIZE = 60000;
      attachment.MAX_SIZE = 60000;
    };
    secrets = {
      mailer = {
        USER = config.age.secrets."smtpuser".path;
        PASSWD = config.age.secrets."smtppasswd".path;
      };
    };
    lfs.enable = true;
    package = pkgs.forgejo;
  };

  # Anubis proof-of-work gate (https://anubis.techaro.lol) between the public
  # edge and Forgejo. Topology inside the container:
  #
  #   OPNsense HAProxy (SNI forward) -> nginx :3000 (TLS, PT-Git cert)
  #       -> anubis 127.0.0.1:${toString anubisPort} (PoW challenge)
  #           -> forgejo 127.0.0.1:${toString forgejoPort} (plain HTTP)
  #
  # Fail-open: if anubis dies or wedges, nginx's backup upstream talks to
  # Forgejo directly, so the gate can never take the site down by itself.
  services.nginx = {
    enable = true;
    # Keep the forward-facing port identical (HAProxy forwards
    # git.pleunetowne.com:3000 by SNI today); onlySSL means no plain HTTP
    # listener.
    defaultSSLListenPort = 3000;
    recommendedProxySettings = true;
    commonHttpConfig = ''
      upstream forgejo_gate {
        server 127.0.0.1:${toString anubisPort} max_fails=3 fail_timeout=30s;
        server 127.0.0.1:${toString forgejoPort} backup;
      }
    '';
    virtualHosts."git.pleunetowne.com" = {
      onlySSL = true;
      sslCertificate = config.age.secrets."PT-Git.crt".path;
      sslCertificateKey = config.age.secrets."PT-Git.key".path;
      locations."/" = {
        proxyPass = "http://forgejo_gate";
        extraConfig = ''
          # 60 MB LFS/upload payloads (FILE_MAX_SIZE / attachment.MAX_SIZE).
          client_max_body_size 64M;
          proxy_http_version 1.1;
          proxy_buffering off;
          proxy_read_timeout 300s;
          proxy_send_timeout 300s;
          proxy_set_header Connection "";
        '';
      };
    };
  };

  services.anubis.instances.forgejo = {
    enable = true;
    settings = {
      # The module defaults BIND_NETWORK/METRICS_BIND_NETWORK to "unix" (and
      # METRICS_BIND to a /run/anubis socket path), whose assertion rejects a
      # plain TCP BIND — pin both to tcp. Metrics stays loopback-only.
      BIND = "127.0.0.1:${toString anubisPort}";
      BIND_NETWORK = "tcp";
      METRICS_BIND = "127.0.0.1:8924";
      METRICS_BIND_NETWORK = "tcp";
      TARGET = "http://127.0.0.1:${toString forgejoPort}";
      DIFFICULTY = 4;
      # A solved challenge should not be good forever: scrapers that farm
      # solved cookies re-pay the cost every 2 hours instead of once a week
      # (upstream default is 7 days).
      COOKIE_EXPIRATION_TIME = "2h";
      SERVE_ROBOTS_TXT = true;
      # Anubis fetching the OG tags of every challenged page would make it
      # render Forgejo pages itself; keep that off.
      OG_PASSTHROUGH = false;
      WEBMASTER_EMAIL = "mitch@pleunetowne.com";
    };

    # Default bot rules stay on (import of meta/default-config.yaml); these
    # rules are appended after them. Every ALLOW below is deliberate: PoW is
    # for anonymous scrapers, not for machines we drive ourselves.
    policy.extraBots = [
      # Git smart-HTTP over HTTPS must never be challenged. Anubis >= 1.28
      # ships a bundled clients/git.yaml ALLOW rule that requires
      # Cache-Control/Pragma no-cache headers, which git only sends on the
      # first request of a session — mid-session push/pull gets challenged
      # (upstream issue #2068, still open). This is the settled replacement:
      # git's protocol fingerprint (UA + Git-Protocol + endpoint path) is
      # unmistakable. Note: requires git protocol v2 (git >= 2.26); clients
      # pinned to protocol v0 fall through to the challenge.
      {
        name = "allow-git-smart-http";
        action = "ALLOW";
        expression = {
          all = [
            ''userAgent.contains("git") || userAgent.contains("Git") || userAgent.contains("libgit") || userAgent.contains("go-git") || userAgent.contains("JGit")''
            ''"Accept-Encoding" in headers && headers["Accept-Encoding"].contains("gzip")''
            ''"Git-Protocol" in headers && headers["Git-Protocol"] == "version=2"''
            ''path.endsWith("/info/refs") || path.endsWith("/git-upload-pack") || path.endsWith("/git-receive-pack") || path.endsWith("/git-upload-archive")''
          ];
        };
      }
      # LFS endpoints (/info/lfs/objects/batch, uploads) are not covered by
      # the smart-HTTP path rule; git-lfs' UA alone is the fingerprint.
      {
        name = "allow-git-lfs";
        user_agent_regex = "(?i)^git-lfs/";
        action = "ALLOW";
      }
      # Actions runners register and poll over long-lived connections and
      # cannot solve a PoW challenge.
      {
        name = "allow-runner-api";
        action = "ALLOW";
        expression = ''path.startsWith("/runner/api/")'';
      }
      # Anything presenting an Authorization header is authenticated (API
      # tokens, basic auth for git-http): let it through untouched.
      {
        name = "allow-authenticated-requests";
        action = "ALLOW";
        expression = ''"Authorization" in headers'';
      }
      # OIDC/OAuth token exchanges happen server-to-server with a form POST
      # and no browser to solve the challenge.
      {
        name = "allow-oauth-token";
        action = "ALLOW";
        expression = {
          all = [
            ''method == "POST"''
            ''path == "/login/oauth/access_token"''
          ];
        };
      }
      # Bot-ish tool UAs weigh heavy: memory-hard argon2id at the high
      # threshold (see policy.settings.thresholds below) makes scraper farms
      # pay real CPU+RAM per request. curl/wget are deliberately NOT here —
      # health checks and ops tooling should stay cheap. A missing UA is
      # already DENIED by the imported default rules (bot/no-user-agent).
      {
        name = "weigh-bot-user-agents";
        user_agent_regex = "(?i:bot|crawler|spider|scraper|scrapy|headless|selenium|puppeteer|playwright|python-requests|okhttp|java/)";
        action = "WEIGH";
        weight.adjust = 20;
      }
    ];

    # Thresholds replace Anubis's built-in defaults. Without them a policy
    # file that only defines `bots` falls back to `legacy-anubis-behaviour`
    # (algorithm "fast", difficulty 4), which a bot solves in milliseconds —
    # that was the whole "bots pass instantly" symptom (upstream issue #1153).
    #
    # First matching threshold wins. "fast" difficulty counts leading zero
    # hex nibbles; wasm algorithms (argon2id) count leading zero BITS, and
    # argon2id is memory-hard: brute-force farms pay RAM per hash, which is
    # why it is preferred over sha256 (GPU solvers) and hashx here.
    #   weight >= 20  bot-ish/empty UA       argon2id d6 = 64 mem-hard hashes
    #   weight >  0   ordinary browser       argon2id d4 = 16 mem-hard hashes
    #               (~1-5 s on a phone; upstream docs recommend 4 for humans)
    # Unmatched (weight 0) traffic passes — allow rules above and the default
    # good-crawler list handle robots/git/API/runner traffic before any weight
    # is ever assigned.
    policy.settings = {
      thresholds = [
        {
          name = "bot-suspicion";
          expression = "weight >= 20";
          action = "CHALLENGE";
          challenge = {
            algorithm = "argon2id";
            difficulty = 6;
          };
        }
        {
          name = "browser-challenge";
          expression = "weight > 0";
          action = "CHALLENGE";
          challenge = {
            algorithm = "argon2id";
            difficulty = 4;
          };
        }
      ];
    };
  };

  # Forgejo has no option for extra templates, and the upstream docs treat
  # custom templates as unsupported, so these hooks are the ones shipped as
  # empty placeholders upstream (`templates/custom/*.tmpl`) rather than an
  # override of a real page. `customDir` is already in ReadWritePaths, and
  # the unit runs as the Forgejo user with `CapabilityBoundingSet = ""`,
  # `NoNewPrivileges` and `PrivateUsers` set, so `install` must not try to
  # chown: the copy lands owned by the service's own user and group.
  #
  # Forgejo overlays `${customDir}/templates` onto its builtin templates
  # (modules/templates/base.go:19 in 17.0.1), which is how the placeholder
  # gets replaced. Templates are still the unsupported route upstream: expect
  # to re-check this include site after a Forgejo upgrade.
  systemd.services.forgejo = {
    preStart = pkgs.lib.mkAfter ''
      install -d -m 0750 ${config.services.forgejo.customDir}/templates/custom
      install -m 0640 ${forgejoBait}/templates/custom/extra_links_footer.tmpl ${config.services.forgejo.customDir}/templates/custom/extra_links_footer.tmpl
    '';
    restartTriggers = [ forgejoBait ];
  };

  nixflakes.makeUser = false;
  # CI deploys this host by copying the closure from the buildvm cache and running
  # `deployctl --toplevel` over ssh: guarded switch, health poll, auto-rollback.
  nixflakes.deploy = {
    enable = true;
    bootPin = false;                      # LXC container: no ESP to pin
    healthUnits = [ "forgejo" ];
  };

  system.stateVersion = "24.11";
}
