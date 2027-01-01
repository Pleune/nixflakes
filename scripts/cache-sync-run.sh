#!/usr/bin/env bash
# Nightly cache sweep driver for the Hermes cron job (no systemd env here).
# Target: the NIGHTLY UPDATE branch — refs/heads/flake-update, i.e. the head of the
# PR the nightly flake-update automation opens. That head tree IS main's tree once
# the PR merges (squash keeps the tree), so sweeping it means the merge deploys
# instantly instead of failing with "no substituter that can build it".
# main itself is not swept: whatever merged was already swept as its PR head.
set -uo pipefail
REPO="https://git.pleunetowne.com/mitchpleune/nixflakes.git"
WORK="/var/lib/nix-drv-publish/nixflakes"
STAMP="${STAMP:-/var/lib/nix-drv-publish/update-stamp}"
TOOLS="${TOOLS:-/home/builder/cache-sync-tools}"
LOG="${LOG:-/home/builder/cache-sync-nightly.log}"
export PATH="$TOOLS/bin:/run/current-system/sw/bin:/usr/bin:/bin"
export GIT_AUTHOR_NAME=hermes GIT_AUTHOR_EMAIL=lab@pleunetowne.com
export GIT_COMMITTER_NAME=hermes GIT_COMMITTER_EMAIL=lab@pleunetowne.com
export export GC_ROOTS_DIR="${GC_ROOTS_DIR:-/home/builder/cache-roots}"
TOKEN_FILE="$HOME/.config/forgejo/token"
BRANCH="flake-update"

{
  echo "===== cache sweep $(date -u '+%F %T UTC') ====="
  mkdir -p "$(dirname "$STAMP")"
  if [ ! -d "$WORK" ]; then git clone "$REPO" "$WORK" || { echo "clone failed"; exit 1; }; fi
  cd "$WORK" || exit 1
  git fetch -q origin "refs/heads/$BRANCH" 2>/dev/null
  if [ $? -ne 0 ]; then echo "no origin/$BRANCH on this revision — nothing to sweep"; exit 0; fi
  sha=$(git rev-parse FETCH_HEAD)

  # Prefer the OPEN nightly PR's head sha: the branch can move between the fetch
  # and the PR being refreshed, and the PR is what will actually merge.
  if [ -f "$TOKEN_FILE" ]; then
    tok=$(cat "$TOKEN_FILE")
    prsha=$(curl -s -m 20 -H "Authorization: token $tok" \
      "https://git.pleunetowne.com/api/v1/repos/mitchpleune/nixflakes/pulls?state=open&limit=20" \
      | tr -d '\n' | sed -n 's/.*"head":{"label":"'"$BRANCH"'"[^}]*"sha":"\([0-9a-f]\{40\}\)".*/\1/p')
    [ -n "$prsha" ] && sha="$prsha"
  fi

  prev=$(cat "$STAMP" 2>/dev/null || echo "")
  if [ "$prev" = "$sha" ]; then echo "cache already at $BRANCH tip $sha — no-op"; exit 0; fi

  git fetch -q origin "$sha" && git checkout -q FETCH_HEAD || { echo "fetch/checkout of $sha failed"; exit 1; }
  echo "building $BRANCH head $sha: $(git log -1 --format=%s | head -c 100)"
  bash scripts/publish-cache.sh
  rc=$?
  [ "$rc" -eq 0 ] && echo "$sha" > "$STAMP"
  echo "SWEEP-EXIT=$rc"
} >> "$LOG" 2>&1
