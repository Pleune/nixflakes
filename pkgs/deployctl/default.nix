{ lib, pkgs }:
# repo-local logic, no upstream counterpart, so no update.sh.
#
# The tool is a single stdlib-only module, so there is nothing to fetch and nothing to build: a
# wrapper that names the interpreter and the commands it shells out to.  Those commands are why
# `deployctl` lives in `pkgs/` rather than being inlined as a shell script — the VM-side build,
# the closure copy, and the health probes all need real binaries in its PATH, and the gate's
# forced command runs it with whatever PATH sshd hands over.
let
  runtimePath = lib.makeBinPath [
    pkgs.git
    pkgs.nix
    pkgs.openssh
    pkgs.curl
    pkgs.gnutar
    pkgs.systemd
  ];
  # The gate has to name sudo's setuid copy, which lives wherever NixOS puts setuid wrappers.  The
  # default is that path; the module passes `config.security.wrapperDir` so the gate follows the host
  # rather than a guess.
  gateFor = sudoPath: pkgs.callPackage ./gate.nix { inherit sudoPath; };
in
pkgs.writeShellScriptBin "deployctl" ''
  # ssh, tar, curl, and systemctl all come from here; a login shell's PATH under the gate has
  # none of them.
  export PATH=${runtimePath}:"$PATH"
  exec ${lib.getExe pkgs.python3} ${./deployctl.py} "$@"
''
// {
  # The login shell of `deployer`, shipped in the same package so the gate and the tool it guards
  # cannot drift apart.  The module wires it into /run/current-system/sw and /etc/passwd, and builds
  # its own with `gateFor` to name the host's setuid sudo.
  gateFor = gateFor;
  gate = gateFor "/run/wrappers/bin/sudo";

  # The scope guard needs root on a live host, so its logic is tested here against synthetic trees
  # instead: temp state dir, synthetic baseline, and every path passed through the environment.
  # It shells out to git and tar, so the test needs both in its PATH; the suite is plain pytest.
  passthru.tests.scope =
    pkgs.runCommand "deployctl-unit-tests"
      {
        nativeBuildInputs = [
          pkgs.python3
          pkgs.python3Packages.pytest
          pkgs.git
          pkgs.gnutar
          pkgs.nix
          pkgs.openssh
          pkgs.curl
          pkgs.systemd
          pkgs.bash
        ];
      }
      ''
        mkdir -p "$out"
        # test_chunk_build.py reaches ../../tools/, so the tree is staged at the
        # depth the suite assumes inside a mini-repo.
        mkdir -p repo/pkgs/deployctl repo/tools
        cp ${./deployctl.py} repo/pkgs/deployctl/deployctl.py
        cp -r ${./tests} repo/pkgs/deployctl/tests
        cp ${../../tools/chunk-build.py} repo/tools/chunk-build.py
        chmod -R u+w repo
        cd repo/pkgs/deployctl
        pytest tests -q > "$out/result.log" 2>&1 || { cat "$out/result.log"; exit 1; }
      '';

  # The gate is a shell script whose whole job is how it reads sshd's argv, so it is tested against
  # a stub standing in for sudo rather than against a live sshd.
  passthru.tests.gate = pkgs.callPackage ./test-gate.nix { };
}
