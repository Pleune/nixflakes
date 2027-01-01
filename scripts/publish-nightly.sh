#!/usr/bin/env bash
# Nightly cache sweep: build the NIGHTLY UPDATE branch into the build VM's nix-serve cache.
#
# Target = refs/heads/flake-update (the head the nightly flake-update automation
# pushes and opens a PR from). The PR head tree IS main's tree after a squash
# merge, so sweeping it means the merge's deploy jobs substitute immediately
# instead of failing with "no substituter that can build it". main is not swept:
# whatever merged was already swept while it was the open PR head.
#
# Runs as the nixflakes-cache-sync.service on-target, and from the build VM via
# the Hermes cron job (scripts/cache-sync-run.sh wraps this with the env that
# job lacks: PATH, GC_ROOTS_DIR, git identity).
set -euo pipefail
REPO="${REPO:-https://git.pleunetowne.com/mitchpleune/nixflakes.git}"
WORK="${WORK:-/var/lib/nix-drv-publish/nixflakes}"
STAMP="${STAMP:-/var/lib/nix-drv-publish/update-stamp}"   # last swept head sha
BRANCH="${BRANCH:-flake-update}"
HEAVY_CORES="${HEAVY_CORES:-4}"
LIGHT_CORES="${LIGHT_CORES:-12}"
TOKEN_FILE="${TOKEN_FILE:-$HOME/.config/forgejo/token}"

mkdir -p "$(dirname "$STAMP")"
[ -d "$WORK" ] || git clone "$REPO" "$WORK"
cd "$WORK"

# Resolve the revision to sweep. Prefer the OPEN nightly PR's head sha (that is the
# revision that will merge); fall back to the branch tip; absent both, do nothing.
sha=""
if git fetch -q origin "refs/heads/$BRANCH" 2>/dev/null; then
  sha="$(git rev-parse FETCH_HEAD)"
fi
if [ -n "$TOKEN_FILE" ] && [ -f "$TOKEN_FILE" ] && command -v curl >/dev/null 2>&1; then
  tok="$(cat "$TOKEN_FILE")"
  prsha="$(curl -s -m 20 -H "Authorization: token $tok" \
    "https://git.pleunetowne.com/api/v1/repos/${REPO#https://git.pleunetowne.com/}pulls?state=open&limit=20" \
    | tr -d '\n' \
    | sed -n 's/.*"head":{"label":"'"$BRANCH"'"[^}]*"sha":"\([0-9a-f]\{40\}\)".*/\1/p')" || true
  [ -n "$prsha" ] && sha="$prsha"
fi
if [ -z "$sha" ]; then
  echo "no open $BRANCH PR and no origin/$BRANCH branch — nothing to sweep"
  exit 0
fi

prev="$(cat "$STAMP" 2>/dev/null || echo "")"
if [ "$prev" = "$sha" ]; then
  echo "cache already at $BRANCH tip $sha — no-op"
  exit 0
fi

git fetch -q origin "$sha" && git checkout -q FETCH_HEAD
echo "building $BRANCH head $sha: $(git log -1 --format=%s | head -c 100)"

bash scripts/publish-cache.sh && echo "$sha" > "$STAMP"
