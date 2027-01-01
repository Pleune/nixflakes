# pi-run — non-interactive driver for the pi coding agent, used by Hermes to
# delegate coding tasks to mitchpi (pi --mode json subprocess: progress lines
# on stderr, the final assistant text on stdout).
#
# callPackage'd from platforms/buildvm.nix rather than overlaid, exactly like
# cua-driver: overlay.nix is outside the deploy-ai gate's allowlist, and only
# the guest needs this.  `pi` is passed in as an argument so the caller picks
# the agent build (mitchpi from perSystem packages).
{
  lib,
  writers,
  pi,
}:
writers.writePython3Bin "pi-run" {
  # stdlib-only script; nothing to pin.
  flakeIgnore = [ "E501" ];
  makeWrapperArgs = [
    # pi-run execs `pi` from PATH (overridable with PI_BIN).
    "--prefix" "PATH" ":" "${lib.makeBinPath [ pi ]}"
  ];
} (builtins.readFile ./pi-run.py)
