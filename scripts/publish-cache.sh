#!/usr/bin/env bash
# Nightly cache sweep: build every platform's toplevel closure on the buildvm
# and publish it via nix-serve-ng (which serves any valid store path), with
# GC roots guarding the whole job.
#
# Root discipline (see tools/gc-roots.sh):
#   - heavy closures are rooted the moment chunk-build lands them
#     (GC_ROOTS_DIR is exported, chunk-build does the acquire),
#   - each platform's toplevel gets a STAGED root (<host>.new) as soon as it
#     builds — the live root still points at the previous nightly closure,
#   - only after EVERY platform succeeded do we commit the staged roots,
#     which atomically drops the old closures' protection once the new sweep
#     is complete.  A failed sweep leaves old roots intact and partial new
#     paths staged, never unprotected.
#
# Usage: publish-cache.sh [host ...]   (default: the fleet platforms)
set -euo pipefail

cd "$(dirname "$0")/.."
export GC_ROOTS_DIR="${GC_ROOTS_DIR:-/home/builder/cache-roots}"
HEAVY_CORES="${HEAVY_CORES:-4}"
LIGHT_CORES="${LIGHT_CORES:-12}"

HOSTS=("$@")
if [[ ${#HOSTS[@]} -eq 0 ]]; then
  HOSTS=(git immich nextcloud notes llm jump nas git-runner1)
fi

for host in "${HOSTS[@]}"; do
  echo "== $host =="
  TOP=".#nixosConfigurations.${host}.config.system.build.toplevel"
  python3 tools/chunk-build.py "$TOP" "$HEAVY_CORES" "$LIGHT_CORES" --run
  OUT=$(nix eval --accept-flake-config --no-update-lock-file --raw "$TOP")
  bash tools/gc-roots.sh acquire "${host}-toplevel" "$OUT"
done

for host in "${HOSTS[@]}"; do
  bash tools/gc-roots.sh commit "${host}-toplevel"
done
echo "publish-cache: ${#HOSTS[@]} platforms built, rooted, and published"
