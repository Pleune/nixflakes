#!/usr/bin/env bash
# Publish eval-born .drv paths of this flake to the buildvm binary cache.
#
# Why: NixOS VM-test checks (e.g. deploy-ai-live-deploy) embed store paths of
# pkgs.runCommand derivations (mini-tree, mini-lock, acceptance fixtures) in
# their derivation contexts.  The nix DAEMON only substitutes during eval-time
# context realization; it never writes content for eval-born paths, and CI
# runs `nix flake check --no-build`, so a runner can only learn such a .drv
# from the cache.  Nothing builds it before the first eval, so no cache can
# serve it (chicken-and-egg).  Fix: on buildvm (the cache host) run a
# DIRECT-mode eval (which does write .drv content) into a scratch store, then
# import the .drv files into the root store via `nix copy --to daemon`, which
# makes nix-serve-ng serve them signed to every CI runner.
#
# Usage: publish-eval-drvs.sh [FLAKE_REF]   (default: current directory)
set -u
REF="${1:-.}"
STORE="${PUBLISH_STORE:-/var/lib/nix-drv-publish/store}"
mkdir -p "$STORE" "$STORE-xdg" "$STORE-cache"
export XDG_DATA_HOME="$STORE-xdg" XDG_CACHE_HOME="$STORE-cache"
export NIX_REMOTE=   # direct mode: eval realizes .drv content into $STORE
NIX="${NIX_BIN:-nix}"
GIT="${GIT_BIN:-git}"
MEM="${PUBLISH_MAX_MEMORY:-4000M}"

eval_attrs() { # <flake-subsystem-ref> <attr-expr>
  "$NIX" eval --raw --accept-flake-config --no-update-lock-file \
    --apply "$2" "$1" 2>/dev/null
}

# Enumerate per-subsystem (a bare `--apply` over `.` fails on defaultPackage).
{
  eval_attrs "$REF#nixosConfigurations" \
    'a: builtins.concatStringsSep "\n" (map (n: ".#nixosConfigurations.${n}.config.system.build.toplevel.drvPath") (builtins.attrNames a)) + "\n"'
  eval_attrs "$REF#checks.x86_64-linux" \
    'a: builtins.concatStringsSep "\n" (map (n: ".#checks.x86_64-linux.${n}.drvPath") (builtins.attrNames a)) + "\n"'
  eval_attrs "$REF#packages.x86_64-linux" \
    'a: builtins.concatStringsSep "\n" (map (n: ".#packages.x86_64-linux.${n}.drvPath") (builtins.attrNames a)) + "\n"'
} | grep -v '^$' > /tmp/publish-attrs.$$ || { echo "attr enumeration failed"; exit 1; }

fail=0
while read -r a; do
  "$NIX" eval --raw --accept-flake-config --no-update-lock-file \
    --store "$STORE" --option max-memory "$MEM" "$a" >/dev/null 2>&1 \
    || { echo "EVAL-FAIL $a"; fail=1; }
done < /tmp/publish-attrs.$$
attrcount=$(wc -l < /tmp/publish-attrs.$$)
rm -f /tmp/publish-attrs.$$

# Import every realized .drv the root store doesn't have yet.  `nix copy
# --to daemon` writes through the root daemon (builder cannot write /nix/store
# directly); .drv nar content is hash-verified by the daemon.
imported=0
for f in "$STORE"/nix/store/*.drv; do
  p="${f#$STORE}"
  nix-store --check-validity "$p" 2>/dev/null && continue
  "$NIX" copy --from "$STORE" --no-check-sigs --to daemon "$p" >/dev/null 2>&1 \
    && { echo "IMPORTED $p"; imported=$((imported+1)); } \
    || echo "IMPORT-FAIL $p"
done
echo "DONE attrs=$attrcount imported=$imported fail=$fail"
exit "$fail"
