#!/usr/bin/env bash
# Cache sweep: build every platform's toplevel closure on the buildvm so
# nix-serve-ng (which serves any valid store path) publishes it, with GC roots
# guarding the whole job.  This is what makes CI's deploy jobs possible: they
# never build — the host runs `nix copy --from <this cache>` and activates.
#
# Root discipline (see tools/gc-roots.sh):
#   - heavy closures are rooted the moment chunk-build lands them
#     (GC_ROOTS_DIR is exported, chunk-build does the acquire),
#   - each platform's toplevel gets a STAGED root (<name>.new) as soon as it
#     builds — the live root still points at the previous closure,
#   - only after EVERY platform succeeded do we commit the staged roots, which
#     atomically drops the old closures' protection once the new sweep is
#     complete.  A failed sweep leaves old roots intact and partial new paths
#     staged, never unprotected.
#
# Per-host tolerance: one platform failing does not abandon the rest (a partial
# cache still lets that host's deploy run), and the job exits non-zero so the
# caller sees the failure.  A previous version of this sweep called
# publish-eval-drvs.sh — plain `nix build` per host with no roots, which let GC
# collect closures mid-build (2026-12-31: torch/onnxruntime wiped from the
# cache).  That script is gone; its old eval/drv-import phase was already dead
# code once the string-embedded store paths were fixed at the source
# (platforms/buildvm-bootstrap.nix path-concat import, live-deploy.nix bare
# toplevel in additionalPaths).
#
# Usage: publish-cache.sh [host ...]   (default: the fleet platforms)
set -uo pipefail

cd "$(dirname "$0")/.."
export GC_ROOTS_DIR="${GC_ROOTS_DIR:-/nix/var/nix/gcroots/nixflakes-cache}"
HEAVY_CORES="${HEAVY_CORES:-4}"
LIGHT_CORES="${LIGHT_CORES:-12}"

# One sweep at a time: build-everything takes hours right after a big bump, and
# two sweeps racing would fight over the same store and roots.
STATE="${PUBLISH_STATE_DIR:-/var/lib/nix-drv-publish}"
mkdir -p "$STATE" 2>/dev/null || STATE="${TMPDIR:-/tmp}"
LOCK="$STATE/publish.lock"
exec 9>"$LOCK" || exit 1
flock -n 9 || { echo "publish-cache: another sweep holds $LOCK — skipping"; exit 1; }

HOSTS=("$@")
if [[ ${#HOSTS[@]} -eq 0 ]]; then
  HOSTS=(git immich nextcloud notes llm jump nas git-runner1)
fi

fail=0
for host in "${HOSTS[@]}"; do
  echo "== $host =="
  TOP=".#nixosConfigurations.${host}.config.system.build.toplevel"
  if python3 tools/chunk-build.py "$TOP" "$HEAVY_CORES" "$LIGHT_CORES" --run; then
    OUT=$(nix eval --accept-flake-config --no-update-lock-file --raw "$TOP")
    bash tools/gc-roots.sh acquire "${host}-toplevel" "$OUT" || fail=1
    echo "BUILT $host -> $OUT"
  else
    echo "BUILD-FAIL $host"
    fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  for host in "${HOSTS[@]}"; do
    # A commit that fails means the new closure is NOT protected by a root, so
    # the sweep has to report failure — the weekly GC would otherwise collect
    # the very closures this cache just published.
    bash tools/gc-roots.sh commit "${host}-toplevel" || fail=1
  done
  if [ "$fail" -eq 0 ]; then
    echo "publish-cache: ${#HOSTS[@]} platforms built, rooted, and published"
  else
    echo "publish-cache: root commit failed on at least one host — staged roots kept"
  fi
else
  echo "publish-cache: sweep had failures — staged roots kept, old closures still protected"
fi
exit "$fail"
