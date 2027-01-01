#!/usr/bin/env bash
# Nightly publish sweep on buildvm — AGENT-DRIVEN, not a systemd timer.
#
# Builds origin/main — the revision CI actually deploys — through
# publish-cache.sh, so the cache serves every host's toplevel closure and the
# deploy jobs' host-side `nix copy` succeeds.  This script used to checkout the
# nightly branch `flake-update`; that branch is gone, so the sweep quietly
# exited 0 without building anything and every main-tip deploy failed with
# "path is required, but there is no substituter that can build it".  A missing
# target branch is now an error, not a silent skip.
#
# The Hermes nightly cron launches this in a BACKGROUND TERMINAL on buildvm
# (nohup), so the run is visible (log under /home/builder/), killable by the
# agent or Mitch mid-build, and never resurrects on reboot.  A systemd timer
# doing multi-hour builds unattended was removed for exactly that reason:
# `builder` cannot stop it between ticks.
#
# Usage (as builder on buildvm):  bash scripts/publish-nightly.sh [REF]  (default main)
# Log convention when launched by the cron:
#   nohup bash /var/lib/nix-drv-publish/nixflakes/scripts/publish-nightly.sh \
#     > /home/builder/publish-nightly.log 2>&1 &
set -u
REPO=/var/lib/nix-drv-publish/nixflakes
REF="${1:-main}"
mkdir -p /var/lib/nix-drv-publish

# The guest's slirp/L3MON path to the git host drops TLS connections
# sporadically ("Unexpected TLS EOF (missing close_notify)") — retry before
# giving up so a transient outage never burns the sweep.
git_retry() {
  for i in 1 2 3; do
    "$@" && return 0
    echo "git attempt $i failed; retrying in $((i*20))s" >&2
    sleep "$((i*20))"
  done
  return 1
}

if [ ! -d "$REPO/.git" ]; then
  git_retry git clone https://git.pleunetowne.com/mitchpleune/nixflakes "$REPO" || exit 1
fi
if git_retry git -C "$REPO" fetch origin "+refs/heads/$REF:refs/remotes/origin/$REF"; then
  git -C "$REPO" checkout -B "$REF" "origin/$REF" || exit 1
else
  echo "no $REF branch on origin — nothing to publish" >&2
  exit 1
fi
echo "publish-nightly: sweeping $REF at $(git -C "$REPO" log -1 --format='%h %s')"
bash "$REPO/scripts/publish-cache.sh"
