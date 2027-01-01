#!/usr/bin/env bash
# Keep the cache serving the newest `main`.
#
# CI deploy jobs never build, so every revision they deploy must already be
# built here.  A merge that lands between sweeps would therefore deploy red, so
# this script is run on a timer (systemd.timer, platforms/buildvm.nix) as well
# as by hand.  It is cheap when nothing changed — a `git fetch` plus one commit
# comparison — which is what makes a periodic timer safe here: the old 6 h timer
# was removed because it rebuilt on every tick and on every boot, and `builder`
# could not stop a multi-hour build between ticks.  The unit runs as `builder`,
# so `pkill -f publish-cache.sh` stops it mid-build, and the commit stamp makes
# both reboot-ticks and no-change ticks free.
#
# Set PUBLISH_REF (default `main`) to sweep another branch; PUBLISH_GIT_URL
# overrides the clone source.  Usage: publish-main.sh [host ...] (default: fleet).
#
# The tick is cheap by design (see platforms/buildvm.nix), so the timer runs
# every few minutes: a merge that lands right after a tick is deployed once the
# next tick builds it, and CI deploy jobs wait for that (CACHE_WAIT).
set -uo pipefail

STATE="${PUBLISH_STATE_DIR:-/var/lib/nix-drv-publish}"
REPO="$STATE/nixflakes"
STAMP="$STATE/main-stamp"
REF="${PUBLISH_REF:-main}"
GIT_URL="${PUBLISH_GIT_URL:-https://git.pleunetowne.com/mitchpleune/nixflakes}"

# One sweep at a time (publish-cache.sh takes the same flock; this keeps the
# checkout itself from racing a manual run).
exec 8>"$STATE/checkout.lock" || exit 1
flock 8 || exit 1

mkdir -p "$STATE" || exit 1
if [ ! -d "$REPO/.git" ]; then
  git clone -q "$GIT_URL" "$REPO" || { echo "publish-main: clone of $GIT_URL failed"; exit 1; }
fi

cd "$REPO" || exit 1
git fetch -q origin "$REF" || { echo "publish-main: fetch of origin/$REF failed"; exit 1; }
TIP=$(git rev-parse "origin/$REF") || exit 1

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$TIP" ]; then
  echo "publish-main: $TIP (origin/$REF) already built and rooted — nothing to do"
  exit 0
fi

# Detached checkout of the exact tip, so `nix eval` hashes the same source CI
# deploys.  The tree is CI/agent-owned scratch; a local commit here is never
# what gets published.
git checkout -q --detach "$TIP" || { echo "publish-main: checkout of $TIP failed"; exit 1; }

export GC_ROOTS_DIR="${GC_ROOTS_DIR:-/home/builder/cache-roots}"
if bash scripts/publish-cache.sh "$@"; then
  echo "$TIP" > "$STAMP"
  echo "publish-main: cache now serves origin/$REF at $TIP"
else
  # No stamp: the next tick retries.  publish-cache.sh kept the old roots intact,
  # so a failed sweep does not unprotect the previously served revision.
  echo "publish-main: sweep failed at $TIP — stamp not written, next tick retries"
  exit 1
fi
