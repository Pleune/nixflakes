{
  pkgs,
  modulesPath,
  config,
  private,
  ...
}:
let
  # needs to match nas host
  nvidia_x11 = pkgs.linuxPackages.nvidia_x11_legacy535;
in
{
  imports = [
    "${modulesPath}/virtualisation/lxc-container.nix"
  ];

  nixpkgs = {
    hostPlatform = {
      #gcc.arch = "alderlake";
      #gcc.tune = "alderlake";
      system = "x86_64-linux";
    };
    config.cudaSupport = true;
    # The ML GPU on this host is a NVIDIA T1000 (Turing TU117, compute capability
    # 7.5).  Left unset, nixpkgs builds every architecture-specific capability
    # (sm_75..sm_121), so onnxruntime compiled flash-attention/moe kernels for
    # sm_90/100/120 that the T1000 cannot execute, and the multi-arch cicc
    # fan-out OOM-killed the 8 GB buildvm.  Pin to the GPU we actually have.
    config.cudaCapabilities = [ "7.5" ];
  };

  environment.systemPackages = with pkgs; [
    vim
    nvidia_x11.bin
  ];
  time.timeZone = "America/Detroit";

  networking = {
    dhcpcd.enable = false;
    useDHCP = false;
    useHostResolvConf = false;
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

  systemd.services = {
    "dev-dri-ownership" = {
      wantedBy = [
        "immich-server.service"
        "immich-machine-learning.service"
      ];
      before = [
        "immich-server.service"
        "immich-machine-learning.service"
      ];
      after = [
        "dev-dri-card0.mount"
        "dev-dri-renderD128.mount"
      ];
      script = ''
        chgrp video /dev/dri/card*
        chgrp render /dev/dri/renderD*
      '';
      serviceConfig = {
        Type = "oneshot";
        User = "root";
      };
    };
    "var-lib-immich-library-ownership" = {
      wantedBy = [
        "immich-server.service"
        "immich-machine-learning.service"
      ];
      before = [
        "immich-server.service"
        "immich-machine-learning.service"
      ];
      after = [ "var-lib-immich-library.mount" ];
      script = ''
        chown -R immich:immich /var/lib/immich/library
      '';
      serviceConfig = {
        Type = "oneshot";
        User = "root";
      };
    };
  };

  hardware = {
    graphics = {
      enable = true;
      extraPackages = with pkgs; [
        intel-media-driver
        libvdpau-va-gl
        nvidia-vaapi-driver
        nvidia_x11.out
        vpl-gpu-rt
      ];
    };
  };

  services.immich = {
    enable = true;
    openFirewall = true;
    host = "::";
    secretsFile = "${config.services.immich.mediaLocation}/env";

    # TODO: remove once https://nixpk.gs/pr-tracker.html?pr=444330
    machine-learning.environment.HF_XET_CACHE = "/var/cache/immich/huggingface-xet";
  };

  users.users.immich.extraGroups = [
    "video"
    "render"
  ];

  nixflakes.agenix.enable = true;
  age.secrets."PT-Immich.key" = {
    file = "${private.secrets}/PT-Immich.key";
    owner = config.services.nginx.user;
  };
  age.secrets."PT-Immich.crt" = {
    file = "${private.secrets}/PT-Immich.crt";
    owner = config.services.nginx.user;
  };

  # TODO: issue upstream
  systemd.services."immich-server".serviceConfig.PrivateDevices = pkgs.lib.mkForce false;
  systemd.services."immich-machine-learning".serviceConfig.PrivateDevices = pkgs.lib.mkForce false;

  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;
    virtualHosts."immich.home.pleunetowne.com" = {
      forceSSL = true;
      sslCertificate = config.age.secrets."PT-Immich.crt".path;
      sslCertificateKey = config.age.secrets."PT-Immich.key".path;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.immich.port}";
        proxyWebsockets = true;
        extraConfig = ''
          client_max_body_size 50000M;
        '';
      };
    };
  };

  nixflakes.makeUser = false;
  # CI deploys this host by copying the closure from the buildvm cache and running
  # `deployctl --toplevel` over ssh: guarded switch, health poll, auto-rollback.
  nixflakes.deploy = {
    enable = true;
    bootPin = false;                      # LXC container: no ESP to pin
    healthUnits = [ "immich-server" "immich-machine-learning" ];
  };

  system.stateVersion = "24.11";
}
