{
  modulesPath,
  pkgs,
  private,
  config,
  ...
}:

{
  imports = [
    "${modulesPath}/virtualisation/lxc-container.nix"
  ];

  # speeds up builds, and also https://github.com/NixOS/nixpkgs/issues/379657
  boot.tmp = {
    useTmpfs = false;
    tmpfsSize = "100G"; # host will compress ram overflow else swap it to nvme
  };

  environment.systemPackages = with pkgs; [ vim ];

  nixpkgs.hostPlatform = {
    # gcc.arch = "alderlake";
    # gcc.tune = "alderlake";
    system = "x86_64-linux";
  };

  networking = {
    dhcpcd.enable = false;
    useDHCP = false;
    useHostResolvConf = false;

    # not supposed to be needed.. but it is?
    firewall.interfaces."podman+".allowedUDPPorts = [
      53
      5353
    ];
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

  nix = {
    settings = {
      max-jobs = 1;
      cores = 8;
      max-substitution-jobs = 2;

      # CI runs here and buildvm prebuilds everything in this repo, so pull
      # from the build VM cache first; cache.nixos.org stays as fallback.
      # Only this CI host knows about buildvm — laptops/other hosts must not.
      substituters = [ "http://buildvm.home.pleunetowne.com:5000" ];
      extra-trusted-public-keys = [
        "buildvm:FxGvssNHWQorQb+T9risF/IWNZ2h/SWY1jqcM2dhh6U="
      ];

      # CI job containers run as uid 0. Trusting them lets the pipeline's
      # NIX_CONFIG (see .forgejo/workflows/build.yaml) override substituters
      # per-job instead of depending on this host's generation, and lets jobs
      # repair store registrations through the daemon. Acceptable because this
      # is the LAN-only CI host that already executes arbitrary pipeline code.
      trusted-users = [ "uid:0" ];

      # Primary binary cache: buildvm builds everything beforehand (the nightly run and
      # manual pushes execute there), so CI substitutes from its LAN cache instead of
      # rebuilding.  NixOS list options append across modules, so this lands BEFORE the
      # cache.nixos.org entry from config/nixos/core/nix — and Nix tries substituters in
      # order, making buildvm the primary with cache.nixos.org as fallback for anything
      # buildvm has never built.
      # The cache is signed (nix-serve-ng on buildvm); the pubkey is in flake.nix's
      # extra-trusted-public-keys, and trust is required because the runner talks to the
      # NixOS daemon (NIX_REMOTE=daemon) — a user-set substituter would be ignored.

      # The gccarch options do not get added until after the hostPlatform is added
      # bootstrap adding them since we know this system is alderlake anyways
      system-features = [
        "gccarch-alderlake"
        "gccarch-broadwell"
        "gccarch-haswell"
        "gccarch-ivybridge"
        "gccarch-sandybridge"
        "gccarch-silvermont"
        "gccarch-skylake"
        "gccarch-x86-64-v2"
        "gccarch-x86-64-v3"
        "gccarch-x86-64-v3"
        "big-parallel"
        "kvm"
      ];
    };

    gc.automatic = false;

    # free 1G of nix store whenever there is less than 20G free
    extraOptions = ''
      min-free = ${toString (20 * 1024 * 1024 * 1024)}
      max-free = ${toString (1 * 1024 * 1024 * 1024)}
    '';
  };

  systemd.timers."delete-system-profiles" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      Unit = "delete-system-profiles.service";
    };
  };

  systemd.services."delete-system-profiles" = {
    script = ''
      ${config.nix.package}/bin/nix profile wipe-history --profile /nix/var/nix/profiles/system --older-than 30d
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };

  virtualisation.podman = {
    enable = true;
    dockerSocket.enable = true;
    autoPrune.enable = true;
    defaultNetwork.settings = {
      dns_enabled = true;
    };
  };

  nixflakes.agenix.enable = true;
  age.secrets = {
    # The forgejo-runner units run DynamicUser=yes — the user exists only at
    # service start, so agenix can't chown the secret to it (activation died
    # with `chown: invalid user: 'forgejo-runner:0'`, exit 4, during a real
    # deploy).  The units read the secrets through LoadCredential= instead:
    # pid 1 reads the file as root and hands it to the unit as
    # $CREDENTIALS_DIRECTORY/<name> — so the files just need to stay
    # root-owned and tight.
    "forgejo_runner_default.token" = {
      file = "${private.secrets}/git-runner1-runner-default.token";
      mode = "0400";
    };
    "forgejo_runner_nix.token" = {
      file = "${private.secrets}/git-runner1-runner-nix.token";
      mode = "0400";
    };
  };

  # uuid-based registration (forgejo-runner >= 13).  The uuid is public and
  # lands in the world-readable config.yaml in the nix store; the token never
  # enters the store — `secrets` points at a root-owned file, which the module
  # loads as the systemd credential named after its path and rewrites the
  # config to reference $CREDENTIALS_DIRECTORY.
  services.forgejo-runner.instances = {
    # Container jobs on docker:// images via the podman socket.
    "default" = {
      enable = true;
      settings.server.connections.forgejo = {
        url = "https://git.pleunetowne.com/";
        uuid = "c5e94570-52be-4d54-8dbe-c4f2cf57dc07";
      };
      secrets.server.connections.forgejo.token_url =
        config.age.secrets."forgejo_runner_default.token".path;
      settings.runner.labels = [
        "ubuntu-22.04:docker://ghcr.io/catthehacker/ubuntu:act-22.04"
        "debian-latest:docker://node:18-bullseye"
        "ubuntu-latest:docker://node:18-bullseye"
      ];
      settings.container = {
        force_rebuild = true;
        force_pull = true;
      };
    };

    # This runner, for 'run-as: nix', allows using nixos from the host
    "nix" = {
      enable = true;
      settings.server.connections.forgejo = {
        url = "https://git.pleunetowne.com/";
        uuid = "7f004ee6-9c16-4ca0-8700-fc4fcefb11b2";
      };
      secrets.server.connections.forgejo.token_url =
        config.age.secrets."forgejo_runner_nix.token".path;
      settings.runner.labels = [
        "nix:docker://node:18-bullseye"
      ];
      settings.runner.timeout = "56h";
      settings.runner.envs = {
        NIX_REMOTE = "daemon";
        PATH = "/nix/var/nix/profiles/system/sw/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${pkgs.nodejs}/bin:${pkgs.podman}/bin";
        NIX_PATH = "nixpkgs=/nix/var/nix/profiles/per-user/root/channels/nixos/nixpkgs";
        NIX_SSL_CERT_FILE = "/nix/var/nix/profiles/system/etc/ssl/certs/ca-bundle.crt";
      };
      settings.container = {
        options = "--mount type=bind,src=/nix,dst=/nix --mount type=bind,src=/etc/containers,dst=/etc/containers,ro --mount type=bind,src=/etc/nix,dst=/etc/nix,ro --mount type=bind,src=/etc/static,dst=/etc/static,ro --cap-add=sys_nice";
        valid_volumes = [
          "/nix"
          "/etc/containers"
          "/etc/nix"
          "/etc/static"
        ];
      };
    };
  };

  # The incus/LXC host provisions a global drop-in
  # (/run/systemd/system/service.d/zzz-lxc-service.conf) whose empty
  # `LoadCredential=` CLEARs the LoadCredential= entries the forgejo-runner
  # module generates for the token credentials, so the runner daemon gets no
  # token and crash-loops.  Re-assert the credential per-unit; per-unit .d
  # drop-ins are sorted after global service.d ones, so zzzz- wins.  Without
  # this, any re-activation (including deploy-git-runner1 itself) takes the CI
  # runners down.  The credential name is the secrets path joined by "__".
  systemd.units."forgejo-runner-default.service.d/zzzz-restore-credential.conf".text = ''
    [Service]
    LoadCredential=server__connections__forgejo__token_url:${config.age.secrets."forgejo_runner_default.token".path}
  '';
  systemd.units."forgejo-runner-nix.service.d/zzzz-restore-credential.conf".text = ''
    [Service]
    LoadCredential=server__connections__forgejo__token_url:${config.age.secrets."forgejo_runner_nix.token".path}
  '';

  # nix-serve used to run here and nix.pleunetowne.com pointed at it, i.e. the
  # CI builder substituted from itself. The signed binary cache now lives on
  # buildvm (platforms/buildvm.nix); nix.pleunetowne.com should forward there.

  nixflakes.makeUser = false;
  # CI deploys this host by copying the closure from the buildvm cache and running
  # `deployctl --toplevel` over ssh: guarded switch, health poll, auto-rollback.
  nixflakes.deploy = {
    enable = true;
    bootPin = false;                      # LXC container: no ESP to pin
    healthUnits = [ "forgejo-runner-default" "forgejo-runner-nix" ];
  };

  system.stateVersion = "25.05";
}
