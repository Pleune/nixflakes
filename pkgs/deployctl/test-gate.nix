# The gate's argv contract, checked against a stub standing in for sudo.
#
# sshd runs a login shell as `-c "<command>"`, so the command arrives in `$2` and as
# SSH_ORIGINAL_COMMAND -- never in `$1`, which is what an earlier gate read, making it refuse every
# command including valid ones.  These cases pin the extraction, the split into argv, and the
# commands that must still be refused.
{
  pkgs,
  lib,
  gateModule ? ./gate.nix,
}:
let
  # Stands in for `sudo -n /run/current-system/sw/bin/deployctl ...`, recording what it was handed.
  stub = pkgs.writeShellScriptBin "stub-sudo" ''
    printf '%s\n' "$@" > "$GATE_TEST_LOG"
  '';
  gate = pkgs.callPackage gateModule {
    sudoPath = lib.getExe stub;
  };
  # Built with no sudoPath, so the path baked into it is the one a real host gets.
  gateDefault = pkgs.callPackage gateModule { };
in
pkgs.runCommand "deployctl-gate-test"
  { nativeBuildInputs = [ pkgs.bash pkgs.gnugrep ]; }
  ''
    mkdir -p "$out"
    gate=${gate}/bin/deployctl-gate
    log="$PWD/argv.log"

    bash -n "$gate"

    pass=0
    fail=0
    rc=0
    err=""

    run() {
      : > "$log"
      rc=0
      # Both streams: the gate answers refusals on stderr, and deployctl's own output would be
      # stdout, and neither should reach the test's own report.
      err=$(env GATE_TEST_LOG="$log" "$@" 2>&1) || rc=$?
    }

    expect_argv() {
      local label=$1 expected=$2
      if [ "$rc" -ne 0 ]; then
        echo "FAIL - $label: gate exited $rc: $err"
        fail=$((fail + 1))
        return
      fi
      if [ "$(cat "$log")" = "$(printf '%s' "$expected")" ]; then
        echo "ok   - $label"
        pass=$((pass + 1))
      else
        echo "FAIL - $label: sudo received [$(tr '\n' '|' < "$log")], wanted [$(printf '%s' "$expected" | tr '\n' '|')]"
        fail=$((fail + 1))
      fi
    }

    expect_refused() {
      local label=$1 needle=$2
      if [ "$rc" -ne 1 ]; then
        echo "FAIL - $label: gate exited $rc, expected 1"
        fail=$((fail + 1))
        return
      fi
      case "$err" in
        *"$needle"*)
          if [ -s "$log" ]; then
            echo "FAIL - $label: refused but still reached sudo: [$(tr '\n' '|' < "$log")]"
            fail=$((fail + 1))
          else
            echo "ok   - $label"
            pass=$((pass + 1))
          fi
          ;;
        *)
          echo "FAIL - $label: exit $rc without the expected message, said: $err"
          fail=$((fail + 1))
          ;;
      esac
    }

    target=/run/current-system/sw/bin/deployctl

    # The default sudo path is the setuid copy, not the store path: sshd's PATH resolves `sudo` to a
    # read-only store copy whose lack of the setuid bit makes sudo refuse every command.
    default_gate=${gateDefault}/bin/deployctl-gate
    if grep -qF '/run/wrappers/bin/sudo' "$default_gate" && grep -qF 'exec "$SUDO" -n' "$default_gate"; then
      echo "ok   - the default gate execs the setuid copy of sudo"
      pass=$((pass + 1))
    else
      echo "FAIL - the default gate does not exec /run/wrappers/bin/sudo:"
      tail -3 "$default_gate"
      fail=$((fail + 1))
    fi

    # sshd's login-shell wiring: `-c <command>`.
    run "$gate" -c 'deployctl --status'
    expect_argv "login shell -c reaches sudo with the flag" "-n
$target
--status"

    run "$gate" -c 'deployctl --repo ssh://builder@127.0.0.1:2224/home/builder/nixflakes --list'
    expect_argv "one command string is split into argv" "-n
$target
--repo
ssh://builder@127.0.0.1:2224/home/builder/nixflakes
--list"

    run "$gate" -c 'deployctl --submit'
    expect_argv "--submit is passed through, stdin left to sshd" "-n
$target
--submit"

    run "$gate" -c 'deployctl'
    expect_argv "a bare deployctl runs, and prints its usage" "-n
$target"

    # A ForceCommand wiring: the client command lives in the environment, and wins over $2.
    run env SSH_ORIGINAL_COMMAND='deployctl --vet' "$gate" -c 'ls /'
    expect_argv "SSH_ORIGINAL_COMMAND beats -c" "-n
$target
--vet"

    run env SSH_ORIGINAL_COMMAND='deployctl --status' "$gate"
    expect_argv "SSH_ORIGINAL_COMMAND alone" "-n
$target
--status"

    # What must never reach sudo.
    run "$gate" -c 'ls /'
    expect_refused "an arbitrary command is refused" "only 'deployctl ...' is accepted here"

    run "$gate"
    expect_refused "an interactive session is refused" "only 'deployctl ...' is accepted here"

    # sshd runs a tty session as `-c <the login shell>`, so the gate's own path arrives this way.
    run "$gate" -c '/run/current-system/sw/bin/deployctl-gate'
    expect_refused "the login shell itself is refused" "only 'deployctl ...' is accepted here"

    run "$gate" -c 'deployctl --status; echo pwned'
    expect_refused "a chained command is refused" "refusing a command containing ';'"

    # `deployctl;` is not a deployctl invocation, so it is refused before the metacharacter scan.
    run "$gate" -c 'deployctl; id'
    expect_refused "a chained command after a bare deployctl is refused" "only 'deployctl ...' is accepted here"

    run "$gate" -c 'deployctl --ref main && reboot'
    expect_refused "a background/chained command is refused" "refusing a command containing '&'"

    run "$gate" -c 'deployctl --repo $(evil)'
    expect_refused "command substitution is refused" "refusing a command containing '$'"

    run "$gate" -c 'deployctl --ref main | tee /dev/null'
    expect_refused "a pipe is refused" "refusing a command containing '|'"

    # Fleet verbs switch a host to a store closure with no patch vetting.  They belong
    # on a fleet host; a guest on the gate host must never reach them, at any position.
    run "$gate" -c 'deployctl --toplevel /nix/store/some-toplevel --sha abc'
    expect_refused "--toplevel is refused on the gate host" "fleet verbs are refused"

    run "$gate" -c 'deployctl --status --rollback'
    expect_refused "a fleet verb smuggled after another flag is refused" "fleet verbs are refused"

    run "$gate" -c 'deployctl --switch-toplevel /nix/store/some-toplevel'
    expect_refused "--switch-toplevel is refused on the gate host" "fleet verbs are refused"

    echo "gate: $pass passed, $fail failed"
    [ "$fail" -eq 0 ]
  ''
