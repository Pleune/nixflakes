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
# 404 here means "buildvm has not built this revision", not a host problem.
NAME="$(basename "$SYS")"
if command -v curl >/dev/null 2>&1 && ! curl -sf -o /dev/null "$CACHE/$NAME.narinfo"; then
  echo "::error::$CACHE does not serve $NAME — this revision was never built on buildvm."
  echo "  Fix: on buildvm as builder — bash scripts/publish-cache.sh $host"
  exit 1
fi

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
if ssh "${SSH_OPTS[@]}" "root@$FQDN" 'command -v deployctl >/dev/null 2>&1'; then
  ssh "${SSH_OPTS[@]}" "root@$FQDN" "deployctl --toplevel '$SYS' --sha '$sha'"
else
  echo "$host runs a pre-deployctl generation: unguarded first activation (installs the guard)"
  ssh "${SSH_OPTS[@]}" "root@$FQDN" "$SYS/bin/switch-to-configuration switch"
fi
