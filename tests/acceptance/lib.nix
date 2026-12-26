# Shared acceptance-test driver. See vmize.nix for what it adapts.
# The test driver forwards `specialArgs` to each node (node.specialArgs option),
# so production specialArgs (inputs, agenix, sysdef, packages, private, hostName)
# reach every nested module exactly as they do under mkSystem.
{ testers, pkgs, lib }:
{ name, platform, fixtures, checks, specialArgs }:
testers.runNixOSTest {
  name = "${name}-acceptance";
  # Driver-level node.specialArgs (probe-verified on this nixpkgs): every module
  # argument production modules expect (agenix, private, sysdef, packages, hostName…)
  # reaches the node config exactly as under mkSystem.
  # pkgsReadOnly = false: production core/nix sets nixpkgs.config (allowUnfree etc.),
  # which the driver would otherwise force read-only from its prebuilt node pkgs.
  node.pkgsReadOnly = false;
  node.specialArgs = specialArgs // {
    hostName = name;
    # Production reads secrets through inputs.private.secrets at eval time; hand
    # the module tree a directory of obviously-fake plaintext stand-ins instead.
    # vmize.nix replaces their contents at boot with real fixtures where needed.
    private = { secrets = ./fake-secrets; };
  };
  nodes.test =
    { ... }:
    {
      imports = [
        ../../modules/nixos
        ../../config/nixos
        # Boot the platform with its LXC container module stripped:
        # lxc-container.nix is entirely unguarded (no mkIf boot.isContainer), so under
        # qemu it leaks a duplicate systemd-udev-trigger upstream unit (unit builder
        # dies on `ln`: File exists), an installBootLoader shim colliding with grub,
        # tarball/squashfs image builders and veth DHCP units.
        # `pkgs or pkgs`: the test driver re-evaluates function modules (e.g. for
        # driverConfiguration.vlans) with bare specialArgs, where production's
        # `_module.args.pkgs` from config/nixos is absent.
        (args:
          let
            m = import ../../platforms/${platform}.nix (args // { pkgs = args.pkgs or pkgs; });
            isLxc = p: builtins.isString p && lib.hasSuffix "virtualisation/lxc-container.nix" p;
          in
          m // { imports = builtins.filter (p: !isLxc p) m.imports; })
        ./vmize.nix
      ];
      nixflakes.acceptance.fixtures = fixtures;
      nixflakes.acceptance.beforeUnits = checks.units;
      nixflakes.acceptance.hosts = checks.hosts or { };
      virtualisation.memorySize = checks.memory or 3072;
      # Jellyfin 12+ hard-fails startup unless /var/lib has 2 GiB free; the test
      # root fs needs headroom above the small qemu default. (MiB, per qemu-vm option.)
      virtualisation.diskSize = checks.disk or 8192;
    };
  testScript =
    { ... }:
    let
      unitChecks = builtins.map (u: ''
        test.wait_for_unit("${u}")
      '') checks.units;
      urlChecks = builtins.map (c: ''
        # This test-driver has no wait_until_open; poll the endpoint itself instead.
        test.wait_until_succeeds(
          "${pkgs.curl}/bin/curl -sS -o /tmp/resp-${c.id}.txt -w '%{http_code}' "
          + "--connect-timeout 15 --resolve ${c.host}:${toString c.port}:127.0.0.1 "
          + "${c.scheme}://${c.host}:${toString c.port}${c.path} | grep -E '${c.accept}'",
        )
      '') checks.urls;
      containsChecks = builtins.map (c: ''
        test.succeed("grep -q '${c.string}' /tmp/resp-${c.id}.txt")
      '') (builtins.filter (c: c ? string) checks.urls);
    in
    ''
      test.start()
      test.wait_for_unit("multi-user.target")
      ${builtins.concatStringsSep "\n" unitChecks}
      # Diagnostic dumps so failed URL checks are debuggable from the test log.
      test.execute("ss -ltnp | head -40 || true")
      test.execute("ip4tables -S 2>/dev/null | head -40 || true")
      ${builtins.concatStringsSep "\n" urlChecks}
      ${builtins.concatStringsSep "\n" containsChecks}
    '';
}
