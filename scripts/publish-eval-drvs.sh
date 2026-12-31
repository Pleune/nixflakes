#!/usr/bin/env bash
# Publish this flake's host toplevel closures to the buildvm binary cache.
#
# The deploy architecture is "buildvm builds everything; hosts pull closures
# from this cache and activate themselves" (.forgejo/workflows/build.yaml), so
# the cache must serve each host's FULL toplevel closure.  Daemon-mode builds
# (the default NIX_REMOTE) write into the root store, which nix-serve-ng signs
# and serves.
#
# The old eval phase — direct-mode eval into a scratch store plus `nix copy
# --to daemon` of every eval-born .drv — existed to break the chicken-and-egg
# for VM-test fixtures whose derivations embedded store paths of other
# eval-born derivations: the `unsafeDiscardStringContext "${pkgs.path}/…"`
# site in platforms/buildvm-bootstrap.nix and the mini-tree/mini-lock string
# embedding in modules/nixos/deployctl/tests/live-deploy.nix.  Both are fixed
# at the source (commit 11695f2: path-concat import, bare toplevel in
# additionalPaths), daemon eval of the previously-poisoned attributes is
# verified clean, and CI checks evaluate in direct mode (NIX_REMOTE=), so
# every remaining derivation references only paths a runner substitutes from
# cache.nixos.org or builds itself.  Nothing publish-but-never-built remains:
# the scratch store, the attr enumeration, and the import loop are gone.
#
# Also gone: the immich onnxruntime `--option cores 1` pre-pass.  The daemon
# IGNORES cores/max-jobs overrides from untrusted users (builder is not a
# trusted user), so that pass never actually ran single-threaded — the OOM fix
# that mattered is the sm_75 capability pin (commit 50d5d09), which cut nvcc's
# cicc fan-out from six architectures to one, plus the deployed nix.conf
# max-jobs=1 cores=6.
#
# Usage: publish-eval-drvs.sh [FLAKE_REF]   (default: current directory)
set -u
REF="${1:-.}"
STATE=/var/lib/nix-drv-publish
mkdir -p "$STATE"
NIX="${NIX_BIN:-nix}"

# One run at a time: build-everything can take hours right after a big bump.
LOCK="$STATE/publish.lock"
exec 9>"$LOCK" || exit 0
flock -n 9 || { echo "already running — skipping"; exit 0; }

hosts=$("$NIX" eval --raw --accept-flake-config --no-update-lock-file \
  --apply 'a: builtins.concatStringsSep " " (builtins.attrNames a)' \
  "$REF#nixosConfigurations" 2>/dev/null)
[ -n "$hosts" ] || { echo "EVAL-FAIL: no nixosConfigurations at $REF"; exit 1; }

# Serial per host AND max-jobs=1: this 8 GB VM OOM-froze (watchdog reboot)
# when immich's two concurrent opencv compiles ran side by side under
# max-jobs=2.  nix.conf's max-jobs=1 enforces this even without the flag;
# hosts that fail to build are reported but not fatal — cache.nixos.org is
# the fallback.
buildfail=0
for h in $hosts; do
  if "$NIX" build --no-link --accept-flake-config --no-update-lock-file \
       --option max-jobs 1 \
       "$REF#nixosConfigurations.$h.config.system.build.toplevel" \
       > "/tmp/publish-$h.log" 2>&1; then
    echo "BUILT $h"
  else
    echo "BUILD-FAIL $h: $(grep -a 'error:' /tmp/publish-$h.log | head -1 | cut -c1-200)"
    buildfail=1
  fi
done
echo "DONE hosts=$(echo $hosts | wc -w) buildfail=$buildfail"
exit "$buildfail"
