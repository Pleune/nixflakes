#!/usr/bin/env bash
# Nightly publish sweep on buildvm — AGENT-DRIVEN, not a systemd timer.
#
# Runs the current nightly PR head (branch `flake-update`) through
# publish-eval-drvs.sh: builds every host toplevel into the root store so
# deploy jobs can treat the cache as complete.  The Hermes nightly cron
# launches this in a BACKGROUND TERMINAL on buildvm (nohup), so the run is
# visible (log under /home/builder/), killable by the agent or Mitch
# mid-build, and never resurrects on reboot.
# A systemd timer doing multi-hour builds unattended was removed for exactly
# that reason: `builder` cannot stop it between ticks.
#
# Usage (as builder on buildvm):  bash scripts/publish-nightly.sh
# Log convention when launched by the cron:
#   nohup bash /var/lib/nix-drv-publish/nixflakes/scripts/publish-nightly.sh \
#     > /home/builder/publish-nightly.log 2>&1 &
set -u
REPO=/var/lib/nix-drv-publish/nixflakes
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
  git_retry git clone https://git.pleunetowne.com/mitchpleune/nixflakes "$REPO" || exit 0
fi
# Build the CURRENT NIGHTLY PR's head, not main: the cache should hold the
# candidate we're about to ship, and main only moves when Mitch merges.
# The nightly job force-pushes the branch, hence the forced refspec; if the
# branch doesn't exist (nightly hasn't run yet) skip rather than fall back
# to main.
if git_retry git -C "$REPO" fetch origin \
     +refs/heads/flake-update:refs/remotes/origin/flake-update; then
  git -C "$REPO" checkout -B flake-update origin/flake-update
else
  echo "no flake-update branch on origin; skipping publish sweep" >&2
  exit 0
fi
bash "$REPO/scripts/publish-eval-drvs.sh" "$REPO"
