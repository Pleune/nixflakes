#!/usr/bin/env bash
# Cache sweep: keep the build VM's nix-serve cache serving the revisions that CI
# deploy jobs will ask for.  Those jobs never build, so a revision that was never
# built here deploys red ("no substituter that can build it").
#
# Two targets, each with its own stamp:
#   main     — origin/main tip.  Merged PRs deploy main, so main must always be
#              served, including revisions that merged before this script existed.
#   update   — the nightly flake-update revision, preferring the OPEN PR's head
#              sha over the branch tip.  A squash merge keeps that head's tree, so
#              sweeping it means the merge's deploy jobs substitute the very moment
#              they run instead of waiting on a build.
# An unresolvable target is skipped, not an error: no flake-update branch/PR is a
# normal state, and a missing main ref means the fetch failed, which we report.
#
# Run by the Hermes agent's nightly job (on buildvm via the host-local wrapper
# scripts/cache-sync-run.sh, which supplies PATH, GC_ROOTS_DIR and git identity).
# There is deliberately no systemd unit or timer for this — see platforms/buildvm.nix.
set -euo pipefail
REPO="${REPO:-https://git.pleunetowne.com/mitchpleune/nixflakes.git}"
WORK="${WORK:-/var/lib/nix-drv-publish/nixflakes}"
STAMP_DIR="${STAMP_DIR:-/var/lib/nix-drv-publish/stamps}"   # one file per target
API="${API:-https://git.pleunetowne.com/api/v1}"
BRANCH="${BRANCH:-flake-update}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"
HEAVY_CORES="${HEAVY_CORES:-4}"
LIGHT_CORES="${LIGHT_CORES:-12}"
TOKEN_FILE="${TOKEN_FILE:-$HOME/.config/forgejo/token}"

mkdir -p "$STAMP_DIR"
[ -d "$WORK" ] || git clone "$REPO" "$WORK"
cd "$WORK"
OWNER_REPO="${REPO#https://*/}"

# Head sha of the open nightly PR, if the API is reachable and a token is present.
open_pr_head() {
  [ -f "$TOKEN_FILE" ] && command -v curl >/dev/null 2>&1 || return 0
  curl -s -m 20 -H "Authorization: token ***" \
    "$API/repos/$OWNER_REPO/pulls?state=open&limit=20" 2>/dev/null \
    | tr -d '\n' \
    | sed -n 's/.*"head":{"label":"'"$BRANCH"'[^}]*"sha":"\([0-9a-f]\{40\}\)".*/\1/p' || true
}

# sweep <target-name> <sha>: build it unless it is already the swept revision.
sweep() {
  local name="$1" sha="$2" stamp="$STAMP_DIR/$name" prev
  if [ -z "$sha" ]; then
    echo "sweep/$name: no revision resolved — skipped"
    return 0
  fi
  prev="$(cat "$stamp" 2>/dev/null || echo "")"
  if [ "$prev" = "$sha" ]; then
    echo "sweep/$name: cache already at $sha — no-op"
    return 0
  fi
  git fetch -q origin "$sha" || { echo "sweep/$name: fetch of $sha failed — skipped"; return 0; }
  git checkout -q FETCH_HEAD
  echo "sweep/$name: building $sha — $(git log -1 --format=%s | head -c 100)"
  bash scripts/publish-cache.sh && echo "$sha" > "$stamp"
}

update_sha=""
if git fetch -q origin "refs/heads/$BRANCH" 2>/dev/null; then
  update_sha="$(git rev-parse FETCH_HEAD)"
fi
pr_sha="$(open_pr_head)"
[ -n "$pr_sha" ] && update_sha="$pr_sha"

main_sha=""
if git fetch -q origin "refs/heads/$MAIN_BRANCH" 2>/dev/null; then
  main_sha="$(git rev-parse FETCH_HEAD)"
fi

sweep main "$main_sha"
sweep update "$update_sha"
