# The host-local deploy contract, tested on a real NixOS VM: `deployctl --toplevel <path> --sha <rev>`
# must pin the running generation, switch, and only then confirm the boot — and when the candidate
# never becomes healthy it must switch back, purge the bad generation, and leave nothing armed.
#
# Candidates are deliberately NOT full NixOS systems: the harness copies every path the test
# script references onto the VM disk, and three real system closures (kernel + initrd + firmware
# each) overflow it.  deployctl only ever talks to a candidate through its contract —
# `bin/switch-to-configuration switch` (which must move the system profile, like the real one)
# and `bin/switch-to-configuration boot` (which must plant a loader entry naming `$out/init`) —
# so a minimal derivation speaking that contract tests the deploy machinery exactly, while the
# ROLLBACK still runs the box's genuine `switch-to-configuration` activation.
{ pkgs, nixosLib, ... }:
let
  # The box's own system: an EFI-boot VM with the deploy module watching one marker unit.
  boxModules = [
    {
      imports = [ ../default.nix ];

      nixflakes.deploy = {
        enable = true;
        healthUnits = [ "deploy-marker" ];
        healthRetries = 4;
        healthWait = 1;
      };

      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;

      # Without this the driver direct-boots via qemu -kernel and never mounts the ESP, so
      # a `switch-to-configuration switch` fails with "efiSysMountPoint = '/boot' is not a
      # mounted partition" while installing the bootloader.  useBootLoader makes the VM boot
      # through systemd-boot on the image's ESP and mounts /boot in the guest (qemu-vm.nix
      # fstab entry `useBootLoader && bootPartition != null`).
      virtualisation.useBootLoader = true;

      # The test driver defaults `system.switch.enable` to false unless the VM installs a
      # bootloader (nixos-test-base.nix "no-switch-to-configuration"), which strips
      # `bin/switch-to-configuration` from the box's own toplevel — and deployctl's rollback
      # switch-back needs exactly that script to return to the base system.
      system.switch.enable = true;

      systemd.services.deploy-marker = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        path = [ pkgs.bash ];
        script = "mkdir -p /run/deploy-test\necho deploy-test-base > /run/deploy-test/marker\n";
      };
      services.openssh = {
        enable = true;
        settings.PermitRootLogin = "yes";
        settings.PermitEmptyPasswords = "yes";
      };
      users.users.root.password = "";
      systemd.services.deployctl-test-forever = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "simple";
        path = [ pkgs.bash ];
        script = "while true; do sleep 60; done";
      };
    }
  ];

  # The base `sw` target as a build-time path: candidates carry it over as their own `sw`,
  # exactly like a real toplevel does (`ln -s ${config.system.path} $out/sw`).  The node adds
  # only virtualisation options on top of boxModules, so this system path is IDENTICAL to the
  # running base's — PATH lookups through /run/current-system/sw stay alive after a switch
  # repoints /run/current-system at a candidate, and `readlink /run/current-system` names the
  # candidate's store dir just like on a real host.  Referencing `system.path` (not the full
  # toplevel) keeps the candidate closure to bin+etc, no kernel/initrd.
  boxEval = nixosLib.nixosSystem {
    system = pkgs.stdenv.hostPlatform.system;
    specialArgs = { inherit pkgs; };
    modules = boxModules ++ [
      # boxModules references `virtualisation.useBootLoader`, which only exists once the
      # qemu-vm module is imported; the test nodes get that import from the harness, a bare
      # nixosSystem does not.
      (pkgs.path + "/nixos/modules/virtualisation/qemu-vm.nix")
    ];
  };
  boxPath = boxEval.config.system.path;

  # NG's `switch` refuses to activate when `/run/current-system/init-interface-version` and the
  # new toplevel's differ (exit 100: "won't take effect until you reboot").  A fake candidate
  # repointing /run/current-system must therefore carry the SAME version string the base
  # toplevel has, or the rollback switch-back of the genuine base system is judged a reboot.
  initInterfaceVersion = boxEval.config.systemd.package.interfaceVersion;

  # A candidate toplevel speaking the deploy contract.  `fail = true` models the candidate that
  # activates cleanly (profile moves, exit 0) but whose watched unit never goes green: the
  # health-gated rollback path, not the switch-failure path.
  mkFakeSystem = name: marker: fail: pkgs.runCommand name { } ''
    mkdir -p $out/bin
    ln -s ${boxPath} $out/sw
    printf 'systemd %s' '${toString initInterfaceVersion}' > $out/init-interface-version
    cat > $out/bin/switch-to-configuration <<'EOFF'
#!/bin/sh
case "$1" in
  switch)
    # A real activation repoints /run/current-system at the new system; do the same.  Capture
    # the binaries from the base `sw` BEFORE the repoint: a bare `rm` deletes the anchor every
    # later PATH lookup (ln, the driver's ssh PATH, deployctl's subprocesses) resolves through,
    # so a PATH-relative `ln` afterwards cannot recreate it.
    BIN=$(readlink -f /run/current-system/sw/bin)
    "$BIN/nix-env" -p /nix/var/nix/profiles/system --set "@TOP@"
    "$BIN/rm" -f /run/current-system
    "$BIN/ln" -s "@TOP@" /run/current-system
    "$BIN/mkdir" -p /run/deploy-test
    echo @MARKER@ > /run/deploy-test/marker
    @STOP@
    exit 0
    ;;
  boot)
    mkdir -p /boot/loader/entries
    printf 'title Deploy test @MARKER@\nlinux @TOP@/kernel\ninitrd @TOP@/initrd\noptions init=@TOP@/init\n' > /boot/loader/entries/@NAME@.conf
    ;;
esac
EOFF
    sed -i "s%@MARKER@%${marker}%g; s%@NAME@%${name}%g; s%@STOP@%${if fail then "/run/current-system/sw/bin/systemctl stop deploy-marker" else "true"}%g; s%@TOP@%$out%g" $out/bin/switch-to-configuration
    chmod 755 $out/bin/switch-to-configuration
    touch $out/init $out/kernel $out/initrd
  '';

  healthyDrv = mkFakeSystem "healthy" "deploy-test-healthy" false;
  healthy2Drv = mkFakeSystem "healthy2" "deploy-test-healthy2" false;
  brokenDrv = mkFakeSystem "broken" "deploy-test-broken" true;
in
{
  name = "deploy-local-host";
  nodes.box = { nodes, config, ... }: {
    imports = boxModules;
    virtualisation.useEFIBoot = true;
    virtualisation.memorySize = 1536;
    virtualisation.diskSize = 8192;
    # The candidates are tiny; registering them makes them valid Nix paths inside the guest,
    # exactly like `nix copy --from <cache>` makes CI's toplevel valid on a real fleet host.
    virtualisation.additionalPaths = [ healthyDrv healthy2Drv brokenDrv config.system.build.toplevel ];
  };

  testScript = ''
    def sleep(seconds):
        import time
        time.sleep(seconds)

    box.start()
    box.wait_for_unit("deploy-marker")
    box.wait_for_unit("multi-user.target")
    box.wait_for_open_port(22)

    # The VM boots its own system without a loader entry (no switch ever ran), so plant one naming
    # the running generation — the pin's precondition on a machine that has been deployed at least
    # once.
    base = box.succeed("readlink -f /run/current-system").strip()
    box.succeed(
        "mkdir -p /boot/loader/entries && printf 'title Deploy test base\\n"
        + "linux " + base + "/kernel\\ninitrd " + base + "/initrd\\noptions init=" + base + "/init\\n'"
        + " > /boot/loader/entries/deploy-test-base.conf"
    )
    box.succeed("deployctl --confirm-boot")
    box.succeed("grep '^default' /boot/loader/loader.conf | grep -q 'deploy-test-base'")

    # A deploy runs in its own transient unit: candidate activation can restart services and cut
    # this driver's ssh connection mid-command.  The wrapper publishes a done-file in the shared
    # /tmp (transient units are PrivateTmp=yes by default) because we only watch the outcome
    # through the connection, and transient units get a PATH without coreutils.
    def run_deploy(name, toplevel, sha, extra_env=""):
        env = "PATH=/run/current-system/sw/bin"
        if extra_env:
            env += " " + extra_env.strip()
        box.succeed(
            f"rm -f /tmp/{name}.txt /tmp/{name}.done && systemd-run --unit=wrap-{name} --collect "
            f"--property=PrivateTmp=no --property='Environment={env}' "
            f"sh -c '/run/current-system/sw/bin/deployctl --toplevel {toplevel} --sha {sha} "
            f"> /tmp/{name}.txt 2>&1; echo RC=$? >> /tmp/{name}.txt; touch /tmp/{name}.done'"
        )
        for _ in range(180):
            if box.execute(f"test -e /tmp/{name}.done")[0] == 0:
                return
            sleep(1)
        raise Exception(f"deploy {name} never finished")

    # Scenario 1: the candidate activates but never turns its watched unit green -> switch back
    # (genuine activation), purge the bad generation, and disarm everything.
    run_deploy("broken", "${brokenDrv}", "baddcafe1234")
    dump = ""
    for cmd in [
        "journalctl -u deployctl-switch --no-pager",
        "journalctl -u wrap-broken --no-pager",
        "cat /tmp/broken.txt",
        "ls -la /var/lib/deployctl/ 2>&1",
        "cat /var/lib/deployctl/rollback-previous 2>&1",
        "cat /boot/loader/loader.conf 2>&1",
    ]:
        code, out = box.execute(cmd)
        dump += cmd + "\n" + out + "\n"
    print(dump)
    box.succeed("grep -q 'rolled back' /tmp/broken.txt")
    box.succeed("journalctl -u deployctl-switch --no-pager | grep -q 'rolled back'")
    box.succeed("! readlink -f /nix/var/nix/profiles/system | grep -q '${brokenDrv}'")
    # The bad generation is purged, not just unlinked.
    box.succeed(
        "! ls /nix/var/nix/profiles/system-* 2>/dev/null | "
        "xargs -r -I{} readlink -f {} | grep -q '${brokenDrv}'"
    )
    box.succeed("! test -e /var/lib/deployctl/pending-commit")
    box.succeed("! test -e /run/systemd/shutdown/scheduled")
    # The rollback's genuine activation restarted the watched unit: the host is green again.
    box.wait_for_unit("deploy-marker")

    # Scenario 2: a healthy candidate lands, gets pinned after health, and is recorded.
    run_deploy("good", "${healthyDrv}", "goodcafe1234")
    box.succeed("grep -q 'is now running goodcafe1234' /tmp/good.txt")
    box.succeed("journalctl -u deployctl-switch --no-pager | grep -q 'is now running goodcafe1234'")
    box.succeed("grep -q deploy-test-healthy /run/deploy-test/marker")
    box.succeed("readlink -f /run/current-system | grep -q '${healthyDrv}'")
    # The pinned entry names the new system: after a reboot, the candidate boots.
    box.succeed(
        "awk '/^default/{print $2}' /boot/loader/loader.conf | xargs -r -n1 basename -s .conf | "
        "xargs -r -I{} grep -q 'init=${healthyDrv}/init' /boot/loader/entries/{}.conf"
    )
    box.succeed("grep -q goodcafe1234 /var/lib/deployctl/commit")
    box.succeed("grep -q goodcafe1234 /var/lib/deployctl/refs.log")
    box.succeed("! test -e /run/systemd/shutdown/scheduled")

    # Scenario 3: a host that opted out of the boot pin (the LXC shape) still deploys and still
    # touches neither the loader default nor a scheduled reboot.  DEPLOYCTL_BOOT_PIN overrides the
    # boot-pin FILE (the module's option writes that file on a real host; /etc is a read-only
    # overlay in the harness, so the file is staged in shared /tmp instead).
    box.succeed("printf 'false\\n' > /tmp/boot-pin-off")
    run_deploy("unpinned", "${healthy2Drv}", "2f00dface1234", extra_env = "DEPLOYCTL_BOOT_PIN=/tmp/boot-pin-off")
    box.succeed("grep -q 'is now running 2f00dface1234' /tmp/unpinned.txt")
    box.succeed("grep -q 2f00dface1234 /var/lib/deployctl/commit")
    box.succeed("! test -e /run/systemd/shutdown/scheduled")
    # The loader default still names the scenario-2 system: an opted-out deploy pins nothing.
    box.succeed(
        "awk '/^default/{print $2}' /boot/loader/loader.conf | xargs -r -n1 basename -s .conf | "
        "xargs -r -I{} grep -q 'init=${healthyDrv}/init' /boot/loader/entries/{}.conf"
    )
  '';
}
