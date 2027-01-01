#!/usr/bin/env bash
# Deploy one fleet host: the host pulls its closure from the buildvm cache and
# activates itself.  Exit 0 means the host is healthy on the new system, so the
# caller may tag the commit.
#
# Architecture: buildvm builds everything; runners never build.  This script
# only *evaluates* the toplevel path and probes the cache for it, so a revision
# that buildvm never built fails here in seconds instead of leaving a runner to
# build the world (which OOMs) or timing out.
#
# Usage: deploy-host.sh <host> <sha>
#   env: DEPLOY_SSH_KEY_FILE (default deploy.key), BUILDVM_CACHE
set -euo pipefail

host="${1:?usage: deploy-host.sh <host> <sha>}"
sha="${2:?usage: deploy-host.sh <host> <sha>}"
KEY="${DEPLOY_SSH_KEY_FILE:-deploy.key}"
CACHE="${BUILDVM_CACHE:-http://buildvm.home.pleunetowne.com:5000}"
FQDN="${host}.home.pleunetowne.com"
SSH_OPTS=(-i "$KEY" -o StrictHostKeychecking=no)

SYS=$(nix eval --raw --accept-flake-config --no-update-lock-file \
  ".#nixosConfigurations.${host}.config.system.build.toplevel.outPath")
echo "$host toplevel: $SYS"

# The built-systems tag gate already proves buildvm built, rooted, and served
# this revision, so there is nothing to wait for: probe once and fail fast.  A
# 404 here means the gate lied (tag without a build — manual dispatch on an
# untagged sha, or a cache outage) and the job should go red immediately rather
# than sit for an hour.  Note the URL is the HASH only: nix-serve serves
# /<hash>.narinfo and rejects `<hash>-<name>.narinfo` with 400.
HASH="$(basename "$SYS")"; HASH="${HASH%%-*}"
if ! curl -sf -o /dev/null "$CACHE/$HASH.narinfo"; then
  echo "::error::$CACHE does not serve $SYS — it was never built+tagged (or the cache is down)."
  echo "  Fix: on buildvm as builder — bash scripts/build-systems.sh current $host"
  exit 1
fi
echo "$host: cache serves $HASH — deploying"

# The host's RUNNING daemon enforces require-sigs with its OWN trust config,
# which predates the buildvm key: the declarative key lives in
# config/nixos/core/nix (extra-trusted-public-keys) and ships INSIDE the
# generation we are about to switch to — chicken-and-egg.  So the copy carries
# a bootstrap bridge:
#   --option extra-trusted-public-keys  additive (does not replace the host's
#     trusted keys); honored because core/nix makes @wheel trusted and root is
#     in wheel.  An UNtrusted root would have this restricted setting silently
#     ignored by nix-daemon — if that ever happens the copy fails exactly as
#     before, loudly.
#   --option narinfo-cache-positive-ttl 0 / negative-ttl 0  the host must
#     re-fetch narinfos NOW: nix-serve-ng signs on serve, but a stale
#     disk-cached narinfo (fetched before the cache signed, or unsigned by the
#     NixOS/nix#16175 push-cache bug) makes copies die path-by-path on
#     otherwise-perfect closures.
ssh "${SSH_OPTS[@]}" "root@$FQDN" \
  "nix copy --from $CACHE \
     --option extra-trusted-public-keys 'buildvm:FxGvssNHWQorQb+T9risF/IWNZ2h/SWY1jqcM2dhh6U=' \
     --option narinfo-cache-positive-ttl 0 --option narinfo-cache-negative-ttl 0 \
     '$SYS'"

# Guarded switch: deployctl pins the running generation, arms the guard reboot,
# switches inside a transient unit, polls the published health probe, and rolls
# back + purges the bad generation if the host comes up sick.
#
# Transition branch: hosts whose RUNNING generation predates nixflakes.deployctl
# have no deployctl and no health probe, so they cannot guard their own first
# switch — the guard ships inside the generation being installed.  That one
# activation is the plain switch-to-configuration CI used before the module
# existed; the switch itself installs deployctl + probes, so every deploy after
# it takes the guarded path and this branch retires once the fleet has rolled
# forward.
# Activation modes.  Default is the guarded live switch (below).  DEPLOY_MODE=boot
# is for hosts that are only ever boot-installed (nas): arm the bootloader entry
# and let the next reboot carry it — no deployctl guard, because an unattended
# boot cannot poll a probe and roll back over ssh mid-boot.  DEPLOY_REBOOT=1
# schedules that reboot instead of forcing one: git-runner1 runs these very jobs,
# so an immediate reboot would kill the workflow before its tag push lands; +1h
# lets the job finish first.
if [ "${DEPLOY_MODE:-switch}" = "boot" ]; then
  ssh "${SSH_OPTS[@]}" "root@$FQDN" "'$SYS/bin/switch-to-configuration' boot"
  if [ "${DEPLOY_REBOOT:-0}" = "1" ]; then
    ssh "${SSH_OPTS[@]}" "$FQDN" 'systemctl reboot --when="+1 hour"'
    echo "$host: bootloader armed for $SYS; reboot scheduled +1h (job keeps running)"
  fi
elif ssh "${SSH_OPTS[@]}" "root@$FQDN" 'command -v deployctl >/dev/null 2>&1'; then
  ssh "${SSH_OPTS[@]}" "root@$FQDN" "deployctl --toplevel '$SYS' --sha '$sha'"
else
  echo "$host runs a pre-deployctl generation: unguarded first activation (installs the guard)"
  ssh "${SSH_OPTS[@]}" "root@$FQDN" "$SYS/bin/switch-to-configuration switch"
fi
