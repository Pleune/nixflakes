# Shared acceptance-test driver. See vmize.nix for what it adapts.
# The test driver forwards `specialArgs` to each node (node.specialArgs option),
# so production specialArgs (inputs, agenix, sysdef, packages, private, hostName)
# reach every nested module exactly as they do under mkSystem.
{ testers, pkgs, lib }:
{ name, platform, fixtures, checks, specialArgs }:
let
  # Opt-in browser evidence: url entries carrying `hostPort` are slirp-
  # forwarded to the driver host's loopback; when the eval sees ACCEPTANCE_SHOTS
  # (build with --impure --option sandbox false) headless Chromium
  # on the driver host screenshots each endpoint into that directory.
  # The dir must be writable by the unsandboxed nixbld build user (e.g.
  # /tmp/acceptance-shots — nixbld cannot traverse /home/<user>).
  # Screenshots are PR evidence, not assertions: failures are swallowed so they
  # can never fail a check. os/subprocess are imported locally: the driver's
  # `ty` type check rejects the runtime-injected `os` global.
  shots = builtins.filter (c: c ? hostPort) checks.urls;
  shotsEnabled = shots != [] && builtins.getEnv "ACCEPTANCE_SHOTS" != "";
  shotsDir = builtins.getEnv "ACCEPTANCE_SHOTS";
  # Chromium runs bare on the driver host: point fontconfig at a real font
  # tree or pages render with missing glyphs.
  fontsConf = pkgs.writeText "acceptance-fonts.conf" ''
    <?xml version="1.0"?>
    <!DOCTYPE fontconfig SYSTEM "fonts.dtd">
    <fontconfig>
      <dir>${pkgs.dejavu_fonts}/share/fonts</dir>
      <cachedir>/tmp/fc-cache-acceptance</cachedir>
    </fontconfig>
  '';
  shotLines =
    if !shotsEnabled then ""
    else
      "import os as _os\nimport subprocess as _sp\n"
      + builtins.concatStringsSep "\n" (builtins.map (c: ''
        try:
            _os.makedirs("${shotsDir}", exist_ok=True)
            _tmp = _os.environ.get("TMPDIR", "/tmp")
            _sp.run(
                [
                    "${pkgs.chromium}/bin/chromium",
                    "--headless=new", "--no-sandbox", "--disable-gpu",
                    "--disable-dev-shm-usage", "--ignore-certificate-errors",
                    "--no-first-run", "--no-default-browser-check",
                    # NOTE: `=` form is required — a separate argv value makes
                    # headless parse "MAP <host> 127.0.0.1" as extra targets.
                    "--host-resolver-rules=MAP ${c.host} 127.0.0.1",
                    "--window-size=1440,900", "--virtual-time-budget=8000",
                    "--timeout=20000", "--hide-scrollbars",
                    "--screenshot=${shotsDir}/${name}-${c.id}.png",
                    "${c.scheme}://${c.host}:${toString c.hostPort}${c.path}",
                ],
                env={**_os.environ, "HOME": _tmp, "XDG_CACHE_HOME": _tmp,
                     "FONTCONFIG_FILE": "${fontsConf}"},
                check=False, timeout=120,
                stdout=_sp.DEVNULL, stderr=_sp.DEVNULL,
            )
        except Exception:
            pass
      '') shots);
in
testers.runNixOSTest {
  name = "${name}-acceptance";
  # Driver-level node.specialArgs (probe-verified on this nixpkgs): every module
  # argument production modules expect (agenix, private, sysdef, packages, hostName…)
  # reaches the node config exactly as under mkSystem.
  # pkgsReadOnly = false: production core/nix sets nixpkgs.config (allowUnfree etc.),
  # which the driver would otherwise force read-only from its prebuilt node pkgs.
  node.pkgsReadOnly = false;
  # Pass the flake's package set (with our overlays) instead of letting the
  # driver instantiate a bare nixpkgs, so nested modules see the same pkgs
  # production's specialArgs carries.
  node.pkgs = pkgs;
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
      nixflakes.acceptance.files = checks.files or { };
      nixflakes.acceptance.beforeUnits = checks.beforeUnits or checks.units;
      nixflakes.acceptance.hosts = checks.hosts or { };
      # Acceptance tests prove services START; they never exercise GPU paths.
      # GPU platforms (immich) legitimately set nixpkgs.config.cudaSupport =
      # true so production gets CUDA torch/opencv; force it off for the test
      # node instead: the CUDA toolkit/nvcc closure is a huge local build, the
      # CUDA-enabled packages are not substitutable, and a service booting
      # against the CPU build of the same versions proves exactly what this
      # suite claims.  The GPU host itself still runs the CUDA closure.
      nixpkgs.config.cudaSupport = lib.mkForce false;
      virtualisation.memorySize = checks.memory or 3072;
      # Jellyfin 12+ hard-fails startup unless /var/lib has 2 GiB free; the test
      # root fs needs headroom above the small qemu default. (MiB, per qemu-vm option.)
      virtualisation.diskSize = checks.disk or 8192;
      # Browser evidence (see shotLines): expose the checked ports on the driver
      # host's loopback via slirp hostfwd. Forwarded connections arrive on the
      # guest's eth0, so the firewall must accept them, not only loopback.
      virtualisation.forwardPorts = map (c: {
        from = "host";
        host.port = c.hostPort;
        guest.port = c.port;
      }) shots;
      networking.firewall.allowedTCPPorts = map (c: c.port) shots;
    };
  testScript =
    { ... }:
    let
      svc = builtins.replaceStrings [ ".service" ] [ "" ] (builtins.head checks.units);
      firstUrl = builtins.head checks.urls;
      unitDiag = u: ''
        "journalctl -b -u ${u} --no-pager -p warning 2>/dev/null | tail -15 "
        + "| awk '{print \"UNIT-DIAG ${u} \" $0 > \"/dev/kmsg\"; fflush(); system(\"sleep 0.55\")}' || true"
      '';
      # A 200 whose body lacks the expected marker needs the actual bytes:
      # dump the response head to kmsg before re-raising.
      bodyDiag = c: ''
        "{ head -c 400 /tmp/resp-${c.id}.txt; echo; } 2>&1 "
        + "| awk '{print \"BODY-DIAG ${c.id} \" $0 > \"/dev/kmsg\"; fflush(); system(\"sleep 0.55\")}' || true"
      '';
      unitChecks = builtins.map (u: ''
        # wait_for_unit fails instantly on 'inactive, no pending jobs'; poll
        # is-active instead so slow first-boot activation (django migrations,
        # DB seeding) still passes, and dump the unit journal on timeout.
        try:
            test.wait_until_succeeds("systemctl is-active --quiet ${u}", timeout=300)
        except Exception:
            test.succeed(${unitDiag u})
            raise
      '') checks.units;
      # Driver commands capture guest stdout (dropped from the log), so dumps go
      # to /dev/kmsg: they appear as `test # [...]` serial lines. The 0.55s sleeps
      # are because printk ratelimits message bursts. NOTE: the driver only shows
      # the TAIL of serial on failure, so keep the dump small and put the most
      # decisive output last (per-unit error journal heads).
      diagCmd =
        let
          # Each entry generates one COMPLETE Python source line (no trailing
          # newline): the shell command continues inside the same string literal.
          unitLines = builtins.concatStringsSep "\n" (builtins.map (u:
            "+ \"; echo ----ERRJOURNAL-${u}----; journalctl -b -u ${u} -p err --no-pager 2>/dev/null | head -8\""
          ) checks.units);
        in
        ''
          "{ code=$(${pkgs.curl}/bin/curl -sSk -m 10 -o /tmp/diagbody.txt -w '%{http_code}' ${firstUrl.scheme}://127.0.0.1:${toString firstUrl.port}${firstUrl.path} || echo connect-failed); "
          + "echo LOOPBACK-CODE $code; head -c 200 /tmp/diagbody.txt || true; "
          + "echo ----LISTEN----; ss -ltnp 2>/dev/null | head -6 || true"
          ${unitLines}
          + "; } 2>&1 "
          + "| awk '{print \"DIAG \" $0 > \"/dev/kmsg\"; fflush(); system(\"sleep 0.55\")}' || true"
        '';
      listenerWaits = builtins.map (c: ''
        # First wait for a TCP listener on the port (hex port in /proc/net/tcp),
        # then poll the endpoint. On timeout, dump live socket state to the test
        # log before re-raising so the failure is debuggable without a rerun.
        try:
            test.wait_until_succeeds(
                # NOTE: indented-string literals keep backslashes verbatim, so the
                # two here reach Python as a backslash escape and the shell gets \b.
                "grep -qiE ':%04X\\b' /proc/net/tcp /proc/net/tcp6" % ${toString c.port},
                timeout=300,
            )
        except Exception:
            test.succeed(${diagCmd})
            raise
      '') checks.urls;
      urlChecks = builtins.map (c: ''
        # This test-driver has no wait_until_open; poll the endpoint itself instead.
        # First-boot setup (DB migrations) can hold the backend down past the default
        # window; checks may raise it via `timeout`.
        try:
            test.wait_until_succeeds(
              "${pkgs.curl}/bin/curl -sSLk -o /tmp/resp-${c.id}.txt -w '%{http_code}' "
              + "--max-redirs 5 --connect-timeout 15 --resolve ${c.host}:${toString c.port}:127.0.0.1 "
              + "${c.scheme}://${c.host}:${toString c.port}${c.path} | grep -E '${c.accept}'",
              timeout=${toString (c.timeout or 120)},
            )
        except Exception:
            test.succeed(${diagCmd})
            raise
      '') checks.urls;
      containsChecks = builtins.map (c: ''
        try:
            test.succeed("grep -q '${c.string}' /tmp/resp-${c.id}.txt")
        except Exception:
            test.succeed(${bodyDiag c})
            raise
      '') (builtins.filter (c: c ? string) checks.urls);
    in
    ''
      test.start()
      test.wait_for_unit("multi-user.target")
      ${builtins.concatStringsSep "\n" unitChecks}
      ${builtins.concatStringsSep "\n" listenerWaits}
      ${builtins.concatStringsSep "\n" urlChecks}
      ${builtins.concatStringsSep "\n" containsChecks}
      ${shotLines}
    '';
}