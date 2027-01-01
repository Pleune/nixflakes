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

# A narinfo is the cache's own signed statement that it serves this path, so a
# 404 here means "buildvm has not built this revision yet".  buildvm builds the
# nightly update revision ahead of the merge (scripts/build-systems.sh set
# `update`), and a squash merge keeps that tree, so the revision a deploy needs
# is normally already in the cache.  When a merge lands mid-sweep it is not a
# failure — wait for the sweep instead of redeploying red.  CACHE_WAIT/CACHE_POLL
# tune the ceiling; a revision buildvm
# will *never* build (a deleted host, a typo'd platform) still fails, just after
# the ceiling.
NAME="$(basename "$SYS")"
WAIT="${CACHE_WAIT:-3600}"
POLL="${CACHE_POLL:-30}"
elapsed=0
while ! curl -sf -o /dev/null "$CACHE/$NAME.narinfo"; do
  if [ "$elapsed" -ge "$WAIT" ]; then
    echo "::error::$CACHE does not serve $NAME after ${WAIT}s — buildvm has not built this revision."
    echo "  Fix: on buildvm as builder — bash scripts/build-systems.sh current $host"
    exit 1
  fi
  echo "waiting for buildvm to publish $NAME ($elapsed/${WAIT}s elapsed)"
  sleep "$POLL"
  elapsed=$((elapsed + POLL))
done

ssh "${SSH_OPTS[@]}" "root@$FQDN" "nix copy --from $CACHE '$SYS'"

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
