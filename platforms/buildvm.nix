# The Hermes agent's execution host: a NixOS guest on ai, reachable over ssh.
# It is also the build machine for ai's own system, so its store holds most of the closure and
# ai's root filesystem stays small.
{ config, inputs, lib, packages, pkgs, ... }:
with lib;
let
  # The guest's outbound identity is the single ai <-> buildvm keypair, grafted into ~builder/.ssh by
  # buildvm-install (modules/nixos/virtualisation/buildvm/default.nix), so the guest authenticates to the
  # git host with the identity ai holds the private half of.  Only the public half belongs in this
  # closure: `private` is a plain flake input, so reading the `.pub` reads a fetched path rather than a
  # derivation and adds no IFD.  platforms/ai.nix spells the same value, and the lock file must point at
  # a revision that contains the file.
  firstLine = text: builtins.elemAt (builtins.match "([^\r\n]+)[\r\n]*" text) 0;
  publicKey = firstLine (builtins.readFile (builtins.unsafeDiscardStringContext "${inputs.private.secrets}/ai_buildvm_id_ed25519.pub"));

  # Must match the name the seed image creates in platforms/buildvm-bootstrap.nix: buildvm-install only
  # grafts the guest's ssh files once that user exists.
  userName = "builder";

  # The bearer key of ai's Hermes api server.  Must match
  # `services.hermes-agent.environment.API_SERVER_KEY` in platforms/ai.nix -- the same literal,
  # spelled on both sides, like every other value that has to agree across host and guest.
  apiServerKey = "hermes-lan-bootstrap";

  # The CLI's config.yaml, seeded by the generation on every switch.  `custom:hermes-server` is
  # the api_server platform of ai's gateway (platforms.api_server in platforms/ai.nix:
  # /v1/chat/completions, /v1/models, /health on 10.0.2.2:8642 -- the qemu NAT host address,
  # reachable from this guest and health-probed by the deploy gate).  With this entry active the
  # CLI sends every turn to the ai-hosted server instead of needing a model or gateway units of
  # its own; `discover_models` picks up the `hermes-agent` model id the server publishes, and
  # `terminal.backend = local` keeps the CLI's shell tool inside this guest rather than ssh'ing
  # back at itself the way ai's gateway config does.
  hermesCliConfig = ''
    model:
      provider: custom:hermes-server
      default: hermes-agent
      context_length: 131072

    providers:
      hermes-server:
        name: Hermes server (ai)
        api: http://10.0.2.2:8642/v1
        transport: chat_completions
        key_env: HERMES_SERVER_API_KEY
        default_model: hermes-agent
        context_length: 131072
        discover_models: true

    terminal:
      backend: local
  '';
in
{
  options = {
    nixflakes.buildvm.diskImage = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Bootable raw disk image (GPT partition table + systemd-boot on its ESP) for the guest
        partition, for reseeding it by hand.  ai installs the seed image instead
        (platforms/buildvm-bootstrap.nix), and the guest grows its own root partition on boot, so
        nothing resizes this image on the host.
      '';
    };

    nixflakes.buildvm.desktop = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install Xvnc + Xfce + a browser.  bot_desktop runs inside this guest
        (services.hermes-agent.settings.bot_desktop.placement = "auto" on ai) and Hermes cannot
        install anything on NixOS: it only checks for these binaries, and its package map covers
        apt/dnf/pacman only (hermes tools/bot_desktop/runtime.py REQUIRED_BINARIES).
      '';
    };
  };

  imports = [ inputs.agenix.nixosModules.age ];

  config = {
    nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

    networking.hostName = "buildvm";

    # ── Build memory ────────────────────────────────────────────────────────────────────
    # The VM is ai's build machine, and a hermes-agent dependency build (node, ffmpeg,
    # onnxruntime) OOM-killed the builder at 7.7 GiB RAM with no swap.  zram gives compressed
    # in-RAM swap (~3x effective capacity on this workload), and limiting jobs caps how many
    # compilers run concurrently, which is what actually blew past the limit.
    # (Re-applied: this block fell out of main during a history rewrite once; `checks`'s
    # buildvm-guest-boot asserts it so it cannot silently vanish again.)
    # Tuned against the 12 vCPU / 8 GiB reality: two *concurrent derivations* are what
    # OOM-froze the guest (two opencv compiles at max-jobs=2), so derivations run strictly
    # one at a time; zram absorbs compiler bursts.  Individual heavy packages that need
    # more threads can raise `nix.buildCores` per-derivation (a drv attribute that sets
    # NIX_BUILD_CORES, so torch/ort honor it too — but only where we opt in).
    # so compile parallelism is capped per derivation.  cores = 4 globally:
    # torch's ninja hardwires MAX_JOBS=$NIX_BUILD_CORES (default.nix preBuild).
    # Measured on the live torch build: a cc1plus peaks ~0.9 GiB, so cores 4
    # runs ~5 GiB of anon against 8 GiB — the spill lands in the 8 GiB zram
    # pool at zstd ~4.7:1 (live mm_stat: 247 MiB orig -> 53 MiB of RAM
    # backing) instead of hitting the OOM killer.  cores 6 is what killed
    # torch_cpu at [1806/3415] (w12) on the old 49% pool; with the 100% pool
    # it would only fail as a nohang SIGTERM after thrashing, so 4 is the
    # ceiling that never leans on the handler.  A per-package fix
    # (enableParallelBuilding or a MAX_JOBS overrideAttrs) would change the
    # derivation hash and kill public-cache hit rate; `cores` is a *runtime*
    # option — it never enters the hash, so substitutions keep working and
    # local builds stay safe.
    zramSwap.enable = true;
    zramSwap.memoryPercent = 100;
    nix.settings.max-jobs = 1;
    nix.settings.cores = 4;

    # nohang: the humane OOM handler.  Without it the kernel OOM killer makes
    # a coin-flip victim and names nothing — that is the root cause of the
    # unattributable build 7-9 deaths ("interrupted by the user").  (It was
    # added in 1b6436e and silently dropped when c2f854f rewrote this block;
    # this restores it, tuned to integrate with the 100% zram pool above.)
    #   * nohang's primary kill test is `MemAvailable <= X AND SwapFree <= Y`
    #     (verified in check_mem_swap_ex of nohang 0.3.0).  With the pool sized
    #     at 100% of RAM the guest may use RAM *plus* ~8 GiB of compressed
    #     swap (~2x effective) before SIGTERM/SIGKILL at 5%/2% MemAvailable
    #     and 10%/4% SwapFree — instead of the kernel killing at the first
    #     RAM squeeze.
    #   * zram_checking_enabled=True: nohang also watches MemUsedZram — the
    #     pool's *real* RAM backing store (mm_stat field 3 = mem_used_total;
    #     observed ~5:1 compression for compiler output on kernel 6.18).  The
    #     thresholds are a share of MemTotal, so compressible data fills the
    #     pool to its capacity before any kill, while an incompressible burst
    #     (ratio -> 1:1, backing eats RAM 1:1) trips the 35%/45% zram limits
    #     long before the pool itself is full.
    #   * psi_checking_enabled=True: sustained pressure-stall (full avg10 over
    #     soft 40 for 30s) kills the worst offender even while swap capacity
    #     remains — catching the thrashing that froze ssh sessions, which is
    #     exactly what this VM used to suffer.
    services.nohang = {
      enable = true;
      configPath = pkgs.runCommand "nohang-buildvm.conf" {} ''
        sed \
          -e 's/^zram_checking_enabled = False/zram_checking_enabled = True/' \
          -e 's/^psi_checking_enabled = False/psi_checking_enabled = True/' \
          -e 's/^warning_threshold_max_zram = 45 %/warning_threshold_max_zram = 25 %/' \
          -e 's/^soft_threshold_max_zram = 55 %/soft_threshold_max_zram = 35 %/' \
          -e 's/^hard_threshold_max_zram = 60 %/hard_threshold_max_zram = 45 %/' \
          ${pkgs.nohang}/etc/nohang/nohang.conf > $out
      '';
    };

    # ── Networking: static addressing on qemu's NAT ────────────────────────────────────
    # `buildvm.service` gives the guest a virtio NIC on qemu's user-mode network and pins the subnet it
    # NATs (`net=10.0.2.0/24`, `host=10.0.2.2`, `dns=10.0.2.3`, `dhcpstart=10.0.2.15`).  The guest is
    # configured to match rather than left to DHCP: this qemu's defaults hand out 240.0.0.1/24 with no
    # default route and no resolver, and a guest with no route cannot fetch nixpkgs or the git host.
    # Change the qemu arguments in modules/nixos/virtualisation/buildvm and these values together.
    #
    # Static addresses need a manager.  With `useNetworkd = false` this falls to nixpkgs' scripted path
    # and `useDHCP = false` means nothing runs at all: the interface comes up with no address, and
    # `ssh -p 2224` hangs after `Connection established` because libslirp forwards to a guest nobody can
    # reach.
    networking.useNetworkd = true;
    networking.useDHCP = false;

    # Matched by MAC on purpose: predictable interface names are not stable across generations of this VM
    # (`ens3` one boot, `enp0s3` the next) and a name-based unit that stops matching fails silently --
    # card `state DOWN`, no address, while `nc -z 127.0.0.1 2224` still reports the port open.
    # Mirrors `nixflakes.virtualisation.buildvm.netGuestMac`, which qemu pins.
    systemd.network.networks."40-buildvm-nat" = {
      matchConfig.MACAddress = "52:54:00:12:34:56";

      networkConfig = {
        DHCP = "no";
        # qemu's NAT gateway and its built-in resolver, which forwards to ai's resolver.  Both are set here
        # rather than through `networking.defaultGateway`/`networking.nameservers` because those are
        # keyed on interface *names*, which is exactly what cannot be relied on.
        DNS = "10.0.2.3";
      };

      # The default route carries a deliberately high metric: it exists for host<->guest management
      # (and as a fallback if the LAN lease dies), but internet egress must leave through the LAN
      # lease so Epic/Cloudflare see the residential IP.  41-buildvm-lan's DHCP route wins at metric 10.
      routes = [ { routeConfig = { Gateway = "10.0.2.2"; Metric = 600; }; } ];

      # libslirp advertises its NAT64 gateway as an IPv6 default route too; same story -- raise its
      # metric so the router's RA default wins for real internet traffic.
      ipv6AcceptRAConfig.RouteMetric = 600;

      # qemu hands this address out over DHCP; taking it statically does not depend on libslirp's pool.
      address = [ "10.0.2.15/24" ];
    };

    # LAN NIC (a bridge tap on ai's physical interface): the router hands this VM a real DHCP
    # lease, so it looks like a home-lan machine instead of a NAT client of ai.  That is the whole
    # point -- Epic/Cloudflare bot-fingerprint ai's datacenter-style egress and refuse browser
    # logins from it, while a residential lease passes Turnstile.  The router's resolver answers
    # the `.home.pleunetowne.com` names (this VM registers as `buildvm`), and its NAT64 answers are
    # the ones ai's Hermes guard already exempts (`security.fake_ip_ranges`).
    #
    # MAC-matched like 40-buildvm-nat for the same reason, mirroring
    # `nixflakes.virtualisation.buildvm.lanNic.mac`.  With the host's lanNic disabled no NIC carries
    # this MAC and the unit is inert.
    systemd.network.networks."41-buildvm-lan" = {
      matchConfig.MACAddress = "52:54:00:12:34:57";

      networkConfig = {
        DHCP = "yes";
        # Router DNS must beat the NAT resolver (10.0.2.3) on the other NIC.
        DNSDefaultRoute = true;
      };

      # The router's IPv6 default route must beat libslirp's NAT64 RA (metric 600 there).
      ipv6AcceptRAConfig.RouteMetric = 10;

      dhcpV4Config = {
        # Beat 40-buildvm-nat's managed default route (metric 600) so internet egress leaves
        # through the lease and Cloudflare sees the residential IP.
        RouteMetric = 10;
      };
    };

    # The guest boots its own disk: qemu gets no -kernel/-initrd/-append, so the loader has to live
    # in the image and `nixos-rebuild switch` inside the guest has to be able to reinstall it.
    system.switch.enable = true;
    # The kernel's EFI stub is what OVMF boots, and systemd-boot is the loader on the ESP.
    boot.loader.grub.enable = false;
    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = true;
    boot.loader.systemd-boot.configurationLimit = 4;

    # The image's root partition is a few GiB; the disk it lands on is 1.82 TiB.  `boot.growPartition`
    # only grows the *partition* (it installs `systemd.services.growpart`, which runs growpart on
    # root's device).  The filesystem is grown by `systemd-growfs-root.service`, and that unit exists
    # only when the fstab entry carries `x-systemd.growfs`, which `autoResize` below is what adds.
    # Without it the partition reaches 1.82 TiB while ext4 stays at the image's few GiB and the guest
    # dies mid-build with `error: write of N bytes: No space left on device`.
    boot.growPartition = true;

    # Serial console because qemu runs -nographic; rd.shell=1 so a boot failure reaches this console
    # instead of timing out a device job in silence.
    boot.kernelParams = [ "console=ttyS0" "rd.shell=1" "panic=0" ];

    # The initrd must have virtio and ext4 before it can mount root.  The ESP is vfat but it is not
    # needed for boot, so systemd mounts /boot after switch root, where modprobe can load vfat from
    # the store.
    boot.initrd.kernelModules = [ "virtio_pci" "virtio_blk" "ext4" ];

    # Name root by the ext4 label make-disk-image writes (mkfs.ext4 -L buildvm) rather than
    # /dev/vda: systemd-fstab-generator writes sysroot.mount from the kernel root= line *before* it
    # reads the initrd fstab, so a second definition of the same node makes the generator fail with
    # "Failed to create unit file ... as it already exists" and the guest drops into Emergency Mode.
    fileSystems."/" = {
      device = "/dev/disk/by-label/buildvm";
      fsType = "ext4";
      # Grows ext4 into the partition boot.growPartition enlarged.  ext4 is resizable, so the
      # `autoResize = true is not supported for this fsType` assertion cannot fire here.
      autoResize = true;
    };

    # The ESP systemd-boot lives on, labelled ESP by make-disk-image.
    fileSystems."/boot" = { device = "/dev/disk/by-label/ESP"; fsType = "vfat"; noCheck = true; };

    # Skip the repo's default user: no password login, no home-manager in a build VM.
    nixflakes.makeUser = false;

    users.users.${userName} = {
      isNormalUser = true;
      # The user manager must run without a login: switch-to-configuration reloads user units for
      # every user with /run/user/<uid>, and a dead manager fails the whole guest switch with
      # status 4 (NOPERMISSION).  Lingering also keeps desktop units alive across ssh churn.
      linger = true;
      shell = pkgs.bash;
      home = "/home/${userName}";
      # In wheel for nix trust only: `config/nixos/core/nix` makes @wheel a nix trusted user, which the
      # in-guest flake switch needs.  There is deliberately no sudo here (see below), so this group
      # grants no privileges beyond nix.
      extraGroups = [ "wheel" ];
      openssh.authorizedKeys.keys = lib.optionals (publicKey != "") [ publicKey ];
    };

    # tmpfiles rules (pi's .pi/agent graft, and anything else) use `builder builder` ownership;
    # without an explicit group the user's primary group is `users` and the group `builder`
    # does not exist — systemd-tmpfiles then warns "Failed to resolve group 'builder'" and
    # exits 65, which the guest-boot test's strict `systemd-tmpfiles --create` assertion catches.
    users.groups.builder = {};

    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        # Key-only root login.  buildvm-install grafts the provisioning key into /root/.ssh, and the
        # switch that makes this guest what it is arrives as root over ssh
        # (modules/nixos/virtualisation/buildvm -> buildvm-provision.service).
        PermitRootLogin = "prohibit-password";
      };
    };

    # The guest user has no sudo: it has no password, so nixpkgs' wheel rule fails rather than falling
    # back to the password-less `%wheel` rule.  Root work arrives over ssh as root, which keeps one
    # auditable path instead of a passwordless root shell for the builder user.
    security.sudo.extraConfig = ''
      Defaults !lecture
    '';

    # Same context-realization trap as platforms/buildvm-bootstrap.nix's diskImage: drop the
    # flake-input context so the import resolves the in-store file directly instead of demanding a
    # nested `<hash>-<hash>-source` path.
    nixflakes.buildvm.diskImage = import (inputs.nixpkgs + /nixos/lib/make-disk-image.nix) {
      inherit pkgs config lib;
      name = "buildvm-disk";
      label = "buildvm";
      format = "raw";
      # GPT with an ESP and an ext4 root, matching the loader above; root is the partition
      # boot.growPartition grows.
      partitionTableType = "efi";
      touchEFIVars = true;
      fsType = "ext4";
      # The partition is ~1.7 TiB; the image only needs the store plus headroom, and the guest
      # grows into the rest on its first boot.
      diskSize = "auto";
      additionalSpace = "4G";
      bootSize = "512M";
    };

    environment.systemPackages = with pkgs; [
      git
      openssh
      nixVersions.latest
      deploy-rs
      jq
      python3 # Hermes' sandbox CDP port relay runs `python3 -c` inside the guest via ssh

      # The pi coding agent (mitchpi) is the guest's coding engine: Hermes delegates
      # substantial coding work to it via `pi-run` (see pkgs/pi-run and the
      # mitchpi-coding Hermes skill).  `packages` is this flake's perSystem packages
      # (flake.nix specialArgs), so the guest gets the exact build `nix build .#mitchpi`
      # produces — jail wrapper, AGENTS.md rules, extensions, and skills included.
      packages.mitchpi
      (callPackage ../pkgs/pi-run { pi = packages.mitchpi; })

      # The Hermes CLI itself.  Whoever shells into this guest -- the agent's ssh backend, or
      # mitch from a terminal -- gets a first-class client of the ai-hosted Hermes server: the
      # builder user's HERMES_HOME is seeded below with a provider pointed at ai's api server,
      # so a plain `hermes` chat works from first boot.  It comes from this flake's
      # `packages.hermes-agent` rather than `services.hermes-agent`: that module runs
      # gateway/backend *units*, and the guest is a client of ai's server, not a second host of
      # it.
      packages.hermes-agent
    ] ++ optionals config.nixflakes.buildvm.desktop (with pkgs; [
      tigervnc # Xvnc
      xfwm4
      xfce4-panel
      xfdesktop
      xfce4-settings # xfsettingsd
      xfce4-terminal
      dbus # dbus-run-session
      xauth
      xdpyinfo
      setxkbmap
      xprop
      chromium
      dejavu_fonts
      # computer_use's MCP driver: Hermes spawns `cua-driver mcp` *inside this guest* over the
      # ssh exec channel (`bot_desktop.placement = "auto"` + ssh backend resolves to terminal
      # placement, hermes services/bot_desktop/placement.py), so the binary has to be on the
      # guest's PATH.  Its absence was the whole computer_use failure: the spawn died with a
      # FileNotFoundError wrapped by the MCP client's TaskGroup into "unhandled errors in a
      # TaskGroup (1 sub-exception)".
      #
      # callPackage'd here rather than overlaid: overlay.nix is outside the deployctl gate's
      # allowlist, and only the guest needs this package.
      (callPackage ../pkgs/cua-driver { })
    ]);

    # pi's provider catalog: the Strata instance ai serves (nixflakes.services.strata in
    # platforms/ai.nix, and the very server Hermes itself runs on), so pi needs no
    # credentials and runs on the same model as the agent delegating to it.  The
    # session-affinity header gives pi its own KV slot (Strata holds one per session,
    # and the server's parallel=2 leaves room for Hermes + pi).  `mitchpi`'s jail
    # (config/pi-coding-agent/profile.nix) bind-mounts ~/.pi/agent/models.json, so
    # tmpfiles grafts the /etc declaration onto the builder user's pi state dir at
    # boot; pi writes sessions/auth elsewhere under ~/.pi/agent, never back into this file.
    environment.etc."pi/models.json".source =
      pkgs.writeText "pi-models.json" (
        builtins.toJSON {
          "$schema" = "https://raw.githubusercontent.com/earendil-works/pi/main/docs/models-configuration.md";
          providers.strata = {
            name = "Strata (local Gyro-M on ai)";
            baseUrl = "http://ai.home.pleunetowne.com:8080/v1"; # must match platforms/ai.nix providers.strata.api
            api = "openai-completions";
            apiKey = "***"; # LAN-unauthenticated endpoint
            models = [
              {
                id = "qwen3.8-flash-next-gyro-gyro-m"; # the id strata-prefetch writes into config.json
                name = "Gyro-M";
                reasoning = false;
                input = [ "text" "image" ];
                contextWindow = 131072; # what ai serves
                maxTokens = 8192;
                headers = { x-strata-session = "pi-agent"; };
              }
            ];
          };
        }
        + "\n"
      );

    # This box is the fleet substitute cache: services.nix-serve serves every
    # valid path in the store, so the store *is* the cache.  GC stays enabled
    # (nix-gc.timer runs the collector) — protection comes from
    # GC roots instead: tools/gc-roots.sh stages --add-root links under
    # $GC_ROOTS_DIR, which must live inside /nix/var/nix/gcroots because that
    # tree is the only thing the collector scans (roots elsewhere protect
    # nothing), tools/chunk-build.py roots
    # each heavy closure output as it builds, and scripts/publish-cache.sh
    # commits the nightly sweep's roots only after every host built.  The
    # 2026-12-31 wipe of 30K unrooted paths (the age cutoff did not help:
    # daemon-built paths carry epoch atimes) is why published closures must
    # carry roots, not just freshness.

    # /tmp here is disk-backed, so scratch state survives a reboot while everything that wrote it
    # (Xvnc :20, browsers, Hermes' bot-desktop screen env) died with the old boot.  The one that
    # bit us: sandbox_host.start() *adopts* a published /tmp/hermes-bot-desktop/<profile>/env
    # DISPLAY without probing that an X server answers it, so after every reboot computer_use
    # spawned cua-driver against a dead display ("no DISPLAY is set").  Wiping /tmp wholesale at
    # boot (systemd's `D! /tmp` rule) makes start() always bring a fresh screen up and takes every
    # other boot-stale scratch file with it.  Runtime /tmp use is untouched — the wipe is boot-only.
    # (The gateway restart case is unaffected: no reboot, the live screen is adopted as designed.)
    boot.tmp.cleanOnBoot = true;

    # Keep build logs from filling the guest disk.
    services.journald.settings.Journal = {
      SystemMaxUse = "512M";
      RuntimeMaxUse = "128M";
    };

    # NixOS VM tests share this host's /nix/store over virtiofs.  virtiofsd is started by the
    # test VM's run script with the fd limits it inherits from the build, but the tests wrap
    # virtiofsd with `--inode-file-handles` so its held-fd count stays far below the default
    # pool no matter how large the store is -- no LimitNOFILE bump is needed here.
    # (Do NOT raise the daemon's LimitNOFILE instead: virtiofsd would then hold one O_PATH fd
    # per shared inode until FUSE FORGET, parking ~100k fds for a single nixpkgs eval.)

    # Hermes' sandbox browser probe (tools/bot_desktop/sandbox_host.py `_CHROMIUM_PROBE`) only
    # accepts a Playwright folder layout ($PLAYWRIGHT_BROWSERS_PATH / /opt/playwright /
    # ~/.cache/ms-playwright), which NixOS never ships.  Pointing that layout at CloakBrowser
    # (stealth Chromium: automation signals like navigator.webdriver and CDP artifacts removed
    # at C++ source level) means the probe passes from first boot AND anti-bot pages (Cloudflare
    # Turnstile) accept the agent-driven browser — stock Chromium fails their attestation.
    # Runs as any user since /opt is world-readable.
    systemd.tmpfiles.rules = [
      # pi's declared provider catalog (environment.etc above) grafted into the builder
      # user's pi state dir, which mitchpi's jail bind-mounts; L+ replaces any hand-written
      # file so the declaration wins on every boot.  The group is `users` — NixOS puts
      # `builder` in `users`, and a nonexistent group makes tmpfiles exit 65 at boot.
      # Explicit parent: tmpfiles' mkdir_p creates intermediate dirs root-owned, and a root-owned
      # ~/.pi under the builder-owned home then trips "unsafe path transition" (exit 73) on every
      # later `systemd-tmpfiles --create`, which the guest-boot test asserts strictly.
      "d /home/${userName}/.pi 0755 ${userName} users -"
      "d /home/${userName}/.pi/agent 0755 ${userName} users -"
      "L+ /home/${userName}/.pi/agent/models.json - - - - /etc/pi/models.json"
    ] ++ lib.optionals config.nixflakes.buildvm.desktop [
      "d /opt/playwright/chromium-1/chrome-linux64 0755 root root -"
      # L+ forces the symlink: plain L leaves a previously-created target (stock
      # Chromium from an older generation) in place forever.
      "L+ /opt/playwright/chromium-1/chrome-linux64/chrome - - - - ${pkgs.cloakbrowser}/bin/chrome"
    ];

    # A browser the agent can drive: browser_exec on ai attaches over CDP to the Chromium here.
    # The bot-desktop display (:20) belongs to the gateway and appears and disappears with its
    # session, so this browser gets its own Xvnc on :21 (VNC viewers reach it through ai at
    # 127.0.0.1:5921; nothing listens on the LAN).  The debug port needs a dedicated user-data-dir:
    # Chrome 136+ silently ignores --remote-debugging-port on the default profile.
    systemd.services.bot-xvnc = lib.optionalAttrs config.nixflakes.buildvm.desktop {
      description = "Xvnc :21 for the agent-driven browser";
      wantedBy = [ "multi-user.target" ];
      # Restart=always loops until Xvnc is up; with the default start-limit a unit that once hit
      # start-limit-hit stays refused until reset-failed, which nothing here ever calls.
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "simple";
        User = userName;
        # Xvnc binds its VNC socket and writes Xauthority under /run, so the runtime dir is the
        # one it needs; StateDirectory would only create /var/lib/bot-browser.
        RuntimeDirectory = "bot-browser";
        ExecStart = ''
          ${pkgs.tigervnc}/bin/Xvnc :21 -geometry 1440x900 -depth 24 \
            -rfbport 5921 -rfbunixpath /run/bot-browser/vnc.sock -rfbunixmode 0600 \
            -SecurityTypes None -AlwaysShared -AcceptSetDesktopSize \
            -desktop agent-browser -auth /run/bot-browser/Xauthority -nolisten tcp
        '';
        Restart = "always";
      };
    };

    systemd.services.chromium-cdp = lib.optionalAttrs config.nixflakes.buildvm.desktop {
      description = "CloakBrowser on :21 with CDP on 9222 (stealth build; forwarded to ai at 127.0.0.1:9225)";
      wantedBy = [ "multi-user.target" ];
      after = [ "bot-xvnc.service" ];
      unitConfig.StartLimitIntervalSec = 0;  # same reasoning as bot-xvnc
      serviceConfig = {
        Type = "simple";
        User = userName;
        StateDirectory = "bot-browser";  # --user-data-dir lives under /var/lib/bot-browser
        Environment = "DISPLAY=:21 XAUTHORITY=/run/bot-browser/Xauthority";
        # The guest kernel keeps user namespaces unprivileged-off, so the wrapper needs --no-sandbox
        # (the bot-desktop launches the same way).
        # CloakBrowser (stealth-patched Chromium): the harness attaches via CDP, and source-level
        # patches keep navigator.webdriver and the CDP artifacts off, which Cloudflare's Turnstile
        # attestation rejects on stock builds.
        ExecStart = ''
          ${pkgs.cloakbrowser}/bin/chrome --no-sandbox --new-window \
            --remote-debugging-port=9222 --user-data-dir=/var/lib/bot-browser/profile \
            --no-first-run --no-default-browser-check
        '';
        Restart = "always";
      };
    };

    # Chrome binds DevTools to 127.0.0.1 only (the --remote-debugging-address flag is ignored by
    # modern builds), but qemu's `hostfwd=tcp:127.0.0.1:9225-:9222` dials the guest's real IP
    # (10.0.2.15), where nothing listens -- the host's 9225 therefore accepts the TCP handshake and
    # hangs, and browser_exec's daemon times out attaching.  Relay the guest-IP port to loopback so
    # the existing hostfwd lands on Chrome.
    systemd.services.chromium-cdp-relay = lib.optionalAttrs config.nixflakes.buildvm.desktop {
      description = "Bridge guest-IP :9222 to Chromium's loopback CDP so qemu's 9225 hostfwd lands";
      wantedBy = [ "multi-user.target" ];
      after = [ "chromium-cdp.service" ];
      unitConfig.StartLimitIntervalSec = 0;  # same reasoning as chromium-cdp
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:9222,bind=10.0.2.15,fork,reuseaddr TCP:127.0.0.1:9222";
        Restart = "always";
      };
    };

    # Seed the builder user's HERMES_HOME so `hermes` on this guest is a client of ai's server
    # from first boot.  This is a systemd oneshot, NOT an activation script: boot activation now
    # runs inside initrd-nixos-activation (stage-1 chroot), and referencing `${userName}:builder`
    # there is doubly wrong — stage-1 systemd can't be talked to, and the `builder` GROUP does
    # not exist on NixOS at all (users.users.builder's primary group is `users`; proven by
    # users-groups.json and three boot-test failures with "invalid group 'builder'").
    # So: run as a service, own files by USER only (`chown builder`, group falls to `users`),
    # and wait briefly for NSS rather than trusting unit ordering (id/getent race is cheap).
    # config.yaml is rewritten on every boot: the provider wiring is a machine fact, not per-user
    # taste, and a stale local edit must not outlive a reboot (`hermes model` switches still
    # persist until the next boot).  .env holds the bearer key and is only created when missing,
    # so hand-added keys survive.  Both files end up 0600 builder-owned; the key literal sits in
    # the unit file exactly as ai's gateway unit carries API_SERVER_KEY.
    systemd.services.hermes-cli-seed = {
      description = "Seed ${userName}'s Hermes CLI config pointed at the ai Hermes server";
      after = [ "systemd-tmpfiles-setup.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig.Type = "oneshot";
      script = ''
        for i in 1 2 3 4 5 6 7 8 9 10; do
          id -u ${userName} >/dev/null 2>&1 && break
          sleep 1
        done
        install -d -m 700 -o ${userName} /home/${userName}/.hermes
        printf '%s' ${lib.escapeShellArg hermesCliConfig} > /home/${userName}/.hermes/config.yaml
        chown ${userName} /home/${userName}/.hermes/config.yaml
        chmod 0600 /home/${userName}/.hermes/config.yaml
        if [ ! -e /home/${userName}/.hermes/.env ]; then
          printf 'HERMES_SERVER_API_KEY=%s\n' ${lib.escapeShellArg apiServerKey} > /home/${userName}/.hermes/.env
          chown ${userName} /home/${userName}/.hermes/.env
          chmod 0600 /home/${userName}/.hermes/.env
        fi
      '';
    };

    # Also kick the seed on `nixos-rebuild switch` (how deployctl applies changes) so a redeploy
    # seeds without waiting for a reboot.  The activation script also runs inside the stage-1
    # initrd chroot at boot, where systemctl talks to initrd's systemd (which has no such unit);
    # the STAGE1 guard skips that pass and leaves boot seeding to the service above.
    system.activationScripts.hermes-cli-trigger = ''
      if [ -z "''${IN_NIXOS_SYSTEMD_STAGE1:-}" ] && [ -e /run/systemd/system ]; then
        systemctl start hermes-cli-seed.service || true
      fi
    '';
    # ── Nix binary cache for CI ────────────────────────────────────────────────────────
    # This VM builds everything before CI does (nightly + manual runs execute here), so it
    # publishes its store over nix-serve-ng and git-runner1 lists it as its FIRST substituter
    # (platforms/git-runner1.nix).  A signed cache is required: unsigned substituters are
    # refused for toplevel store paths by the NixOS deploy/rebuild paths.  The nar content is
    # still verified against the store-path hash, so plain HTTP on the LAN is fine — the key
    # only proves provenance.  Sign with buildvm:FxGvssNHWQorQb+T9risF/IWNZ2h/SWY1jqcM2dhh6U=
    # (registered in flake.nix nixConfig).
    age.identityPaths = [ "/home/builder/.ssh/id_ed25519" ];
    age.secrets."buildvm-nix-serve.key" = {
      file = "${inputs.private.secrets}/buildvm-nix-serve.key.age";
      mode = "600";
    };

    services.nix-serve = {
      enable = true;
      package = pkgs.nix-serve-ng;
      secretKeyFile = config.age.secrets."buildvm-nix-serve.key".path;
      openFirewall = true;
    };

    # The cache must serve the newest `main`, because CI deploy jobs never
    # build: a revision that was never built here deploys red.  scripts/publish-
    # nightly.sh resolves the NIGHTLY UPDATE revision — the head of the open
    # flake-update PR, falling back to origin/flake-update — fetches it into
    # /var/lib/nix-drv-publish/nixflakes (builder-owned scratch checkout), runs
    # scripts/publish-cache.sh when that head is new, and stamps the sha so
    # unchanged ticks cost one `git fetch`.  Sweeping the PR head rather than
    # main matters: a squash merge keeps the head tree, so the merge's deploy
    # jobs substitute from paths that are already served.  It builds every host
    # toplevel with GC roots, so nix-serve above publishes complete closures
    # that hosts pull and activate themselves.
    #
    # Timer-driven, but safe to leave running: the stamp makes reboot-ticks and
    # no-change ticks free (the old 6 h timer was removed precisely because it
    # rebuilt every tick and every boot), and the unit runs as `builder`, so a
    # long build is stopped with `pkill -f publish-cache.sh` rather than waiting
    # for root.  On the build VM's live generation the same sweep runs from the
    # Hermes cron job instead, because this unit only appears once it deploys.
    systemd.services.nixflakes-cache-sync = {
      description = "Build the nightly update PR head into the substitute cache";
      serviceConfig = {
        Type = "oneshot";
        User = userName;
        # `WorkingDirectory` must exist for a User= service, and on a fresh
        # buildvm /var/lib/nix-drv-publish does not: point the unit at the user's
        # home (always present) and let `+`-prefixed pre-start create the scratch
        # dir as root, owned by the service user, before publish-nightly.sh
        # clones into it.
        # Both directories are created as root (`+`) and handed to the service
        # user: the scratch checkout, and the GC-roots directory, which has to be
        # inside /nix/var/nix/gcroots for the collector to see it at all.
        ExecStartPre = "+${pkgs.bash}/bin/bash -c 'mkdir -p /var/lib/nix-drv-publish /nix/var/nix/gcroots/nixflakes-cache && chown ${userName} /var/lib/nix-drv-publish && chown ${userName} /nix/var/nix/gcroots/nixflakes-cache'";
        WorkingDirectory = "/home/${userName}";
        ExecStart = "${pkgs.bash}/bin/bash /var/lib/nix-drv-publish/nixflakes/scripts/publish-nightly.sh";
        TimeoutStartSec = "infinity";
      };
    };
    systemd.timers.nixflakes-cache-sync = {
      description = "Keep the substitute cache at the nightly update PR head";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5m";
        OnUnitActiveSec = "5m";
        AccuracySec = "1m";
        Persistent = true;
      };
    };

    system.stateVersion = "25.05";
  };
}
