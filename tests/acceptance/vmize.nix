# VM-ization + secret fixtures for the acceptance tests (see lib.nix).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixflakes.acceptance;
  secrets = config.age.secrets;
in
{
  options = with lib; {
    nixflakes.acceptance.fixtures = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Plaintext fixture per age secret name (the name used in age.secrets).";
    };
    nixflakes.acceptance.files = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Arbitrary plain files (absolute path -> content) written by the fixtures unit.";
    };
    nixflakes.acceptance.beforeUnits = mkOption {
      type = with types; listOf str;
      default = [ ];
      description = "Units that must start AFTER the fixtures are written.";
    };
    nixflakes.acceptance.hosts = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = { };
      description = "Extra /etc/hosts entries so LAN DNS names resolve in the test VM.";
    };
  };

  config = {
    # Container configs import lxc-container.nix; the test driver boots a real
    # VM, so out-rank that declaration. mkForce (1400) is required — mkOverride 990
    # loses to plain module definitions (priority 1000) on this nixpkgs, probe-verified.
    boot.isContainer = lib.mkForce false;

    # (Bootloader left to test defaults: qemu disks boot via the config's own
    # installBootLoader; the lxc shim that collided with it is stripped in lib.nix.)

    # Container configs match the LXC NIC by name and disable DHCP helpers; give the qemu
    # NIC what it actually gets, and never block boot on "required for online".
    systemd.network.networks."99-acceptance" = {
      matchConfig.Name = "ens3v* eth* en*";
      networkConfig.DHCP = "ipv4";
      linkConfig.RequiredForOnline = "no";
    };
    networking.useDHCP = lib.mkOverride 990 true;
    systemd.network.wait-online.enable = false;

    # LAN names resolve to loopback: configs parse, upstreams just don't answer.
    networking.hosts = lib.mkMerge (
      map (ips: { "${lib.head ips}" = lib.tail ips; }) (lib.attrValues cfg.hosts)
    );

    # agenix would decrypt production age files with production identities — impossible here.
    # Empty its activation scripts; the fixtures unit below writes the plaintext instead.
    # A dummy (nonexistent) identity keeps agenix's "identityPaths must be set"
    # assertion happy without ever being read — the activation scripts are inert.
    system.activationScripts.agenix = lib.mkForce "";
    system.activationScripts.agenixChown = lib.mkForce "";
    system.activationScripts.agenixInstall = lib.mkForce "";
    system.activationScripts.agenixNewGeneration = lib.mkForce "";
    age.identityPaths = lib.mkForce [ "/run/acceptance-unused-age-identity" ];

    systemd.services.acceptance-fixtures = lib.mkIf (cfg.fixtures != { } || cfg.files != { }) {
      wantedBy = [ "multi-user.target" ];
      before = cfg.beforeUnits;
      unitConfig.DefaultDependencies = false;
      serviceConfig.Type = "oneshot";
      script =
        let
          entries = (lib.mapAttrsToList (name: content:
            let
              owner = secrets.${name}.owner or "root";
            in
            {
              inherit name content;
              path = secrets.${name}.path;
              owner = owner;
              group = secrets.${name}.group or owner;
              mode = secrets.${name}.mode or "0400";
            }) cfg.fixtures) ++ (lib.mapAttrsToList (path: content: {
              inherit path content;
              # World-readable on purpose: these stand-ins (e.g. immich's env file)
              # are read by non-root service users; production secrets stay in fixtures.
              owner = "root";
              group = "root";
              mode = "0644";
            }) cfg.files);
          write = e: ''
            install -d -m 0755 $(dirname ${lib.escapeShellArg e.path})
            printf '%s\n' ${lib.escapeShellArg e.content} > ${lib.escapeShellArg e.path}
            chown ${lib.escapeShellArg "${e.owner}:${e.group}"} ${lib.escapeShellArg e.path}
            chmod ${lib.escapeShellArg e.mode} ${lib.escapeShellArg e.path}
          '';
        in
        builtins.concatStringsSep "\n" (builtins.map write entries);
    };
  };
}
