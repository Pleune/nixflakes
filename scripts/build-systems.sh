#!/usr/bin/env bash
# build-systems.sh — build every platform's toplevel closure on the build VM so
# nix-serve-ng publishes it, and keep those closures GC-rooted.  CI deploy jobs
# never build: a host runs `nix copy --from <this cache>` and activates, so the
# revision a deploy targets has to have been built here first.
#
# Usage: build-systems.sh [SET] [--rev REV] [host ...]
#   SET     root set to maintain (default: current).  Roots are named
#           "<set>-<host>-toplevel", so two revisions can be protected at once
#           without fighting over the same root names.  The fleet convention is:
#             current — what deploys run against today (origin/main tip)
#             update  — the nightly update revision, i.e. the open flake-update
#                       PR head, which becomes main's tree when the PR merges
#   --rev   git revision to build: it is fetched and checked out into $WORK, then
#           built with THIS copy of the tooling.  Tooling is a build driver, not
#           part of the closure, so a revision does not need its own script to be
#           swept — that coupling is what made an unmerged branch unsweepable.
#           Omit it to build the tree you are standing in.
#   host    restrict to these platforms (default: the fleet list below)
#
# Example — the sets the agent maintains:
#   bash scripts/build-systems.sh current --rev "$(git rev-parse origin/main)"
#   bash scripts/build-systems.sh update  --rev "$flake_update_pr_head_sha"
#   bash scripts/build-systems.sh pr42    --rev refs/pull/42/head
#     # a chat-driven "build this PR": set pr42 keeps its own roots and tag until
#     # scripts/reconcile.sh retires it after the PR merges and `current` covers it.
#
# Deploy proof: a fully successful set pushes a tag at the built sha on
# TAG_REMOTE (default the upstream repo) and records it in $STATE/tags.tsv.
# The deploy workflow (.forgejo/workflows/build.yaml) triggers on pushes to
# main AND pushes of built-systems-* tags, gated on proof: it deploys only
# main's tip, and only when a built-systems-* tag points AT the tip (a PR
# head I built, FF-merged — the merge itself deploys) or at a commit with an
# IDENTICAL tree (rebase merge: new sha, same store paths, cache serves
# them).  A PR-head tag push fires once and skips instantly ("not on main");
# merges nobody built skip in seconds instead of timing out on the publish
# wait.  PUSH_TAG=0 suppresses; scripts/reconcile.sh keeps tags and roots
# mirrored (and retries a failed push).
#
# Stamp: a --rev run that equals $STATE/stamps/<set> is a no-op, so a periodic
# tick costs one `git fetch`.  FORCE=1 builds anyway.
#
# Root discipline (see tools/gc-roots.sh):
#   - heavy closures are rooted the moment chunk-build lands them
#     (GC_ROOTS_DIR is exported; chunk-build does the acquire),
#   - each toplevel gets a STAGED root (<name>.new) as soon as it builds, so the
#     live root still points at the previous closure while the new one is built,
#   - only after EVERY platform succeeds do we commit the staged roots, which
#     atomically drops the old set's protection once the new sweep is complete.
#     A failed run leaves old roots intact and partial new paths staged — never
#     unprotected.  A commit that fails reports failure: the weekly GC would
#     otherwise collect the closures this cache just published.
#
# Per-host tolerance: one failing platform does not abandon the rest (a partial
# cache still lets the other hosts' deploys run), and the exit code is non-zero.
set -uo pipefail

if [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; then SET="$1"; shift; else SET="current"; fi
REV=""
HOSTS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --rev) REV="${2:?--rev needs a revision}"; shift 2 ;;
    *) HOSTS+=("$1"); shift ;;
  esac
done
SCRIPT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

export GC_ROOTS_DIR="${GC_ROOTS_DIR:-${HOME:?HOME must be set}/.local/state/nix/gcroots/nixflakes}"
HEAVY_CORES="${HEAVY_CORES:-4}"
LIGHT_CORES="${LIGHT_CORES:-12}"
REPO="${REPO:-https://git.pleunetowne.com/mitchpleune/nixflakes.git}"
WORK="${WORK:-/var/lib/nix-drv-publish/nixflakes}"

STATE="${PUBLISH_STATE_DIR:-/var/lib/nix-drv-publish}"
mkdir -p "$STATE" 2>/dev/null || STATE="${TMPDIR:-/tmp}"
mkdir -p "$STATE/stamps" 2>/dev/null || true

# One sweep at a time: build-everything takes hours after a big bump, and two
# sweeps racing would fight over the same store and roots.  A --rev run delegates
# to the checked-out revision's own copy of this script, which would otherwise
# block on the lock this process already holds — BUILD_SYSTEMS_LOCKED says "the
# lock is held by an ancestor", so only the outermost run contends for it.
LOCK="$STATE/build-systems.lock"
if [ "${BUILD_SYSTEMS_LOCKED:-}" != "1" ]; then
  exec 9>"$LOCK" || exit 1
  flock -n 9 || { echo "build-systems: another run holds $LOCK — skipping"; exit 1; }
fi
export BUILD_SYSTEMS_LOCKED=1

if [ -n "$REV" ]; then
  [ -d "$WORK" ] || git clone -q "$REPO" "$WORK"
  if ! git -C "$WORK" fetch -q origin "$REV" 2>/dev/null; then
    # A failed --rev fetch used to "skip" with exit 0 — a silent no-op that
    # looked like success downstream (the audit chain ran zero builds and still
    # reported green).  Asking for a revision you cannot fetch is an error.
    echo "build-systems/$SET: FATAL — fetch of $REV failed (ref does not exist upstream?)" >&2
    exit 1
  fi
  sha="$(git -C "$WORK" rev-parse FETCH_HEAD)"
  stamp="$STATE/stamps/$SET"
  if [ "${FORCE:-0}" != "1" ] && [ "$(cat "$stamp" 2>/dev/null || echo "")" = "$sha" ]; then
    echo "build-systems/$SET: cache already at $sha — no-op"
    exit 0
  fi
  git -C "$WORK" checkout -q FETCH_HEAD
  echo "build-systems/$SET: building $sha — $(git -C "$WORK" log -1 --format=%s | head -c 100)"
  TREE="$WORK"
fi

cd "${TREE:-$SCRIPT_ROOT}"
# A tag needs the commit this tree came from; a --rev run already resolved sha.
[ -n "${sha:-}" ] || sha="$(git rev-parse HEAD 2>/dev/null || echo '')"

FLEET=(git immich nextcloud notes llm jump nas git-runner1)
if [[ ${#HOSTS[@]} -eq 0 ]]; then
  HOSTS=("${FLEET[@]}")
fi

# Pruning is only justified when the live sets really cover the fleet: a partial
# run that pruned would drop the protection of hosts it never built, and this
# store IS the cache those hosts deploy from.
full_set=1
[[ ${#HOSTS[@]} -eq ${#FLEET[@]} ]] || full_set=0
if [ "$full_set" -eq 1 ]; then
  for h in "${HOSTS[@]}"; do
    case " ${FLEET[*]} " in *" $h "*) ;; *) full_set=0 ;; esac
  done
fi

fail=0
for host in "${HOSTS[@]}"; do
  echo "== $SET/$host =="
  TOP=".#nixosConfigurations.${host}.config.system.build.toplevel"
  if python3 tools/chunk-build.py "$TOP" "$HEAVY_CORES" "$LIGHT_CORES" --run; then
    OUT=$(nix eval --accept-flake-config --no-update-lock-file --raw "$TOP")
    bash tools/gc-roots.sh acquire "${SET}-${host}-toplevel" "$OUT" || fail=1
    echo "BUILT $host -> $OUT"
  else
    echo "BUILD-FAIL $host"
    fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  for host in "${HOSTS[@]}"; do
    bash tools/gc-roots.sh commit "${SET}-${host}-toplevel" || fail=1
  done
  # Committed links are not yet protection: nix collects what it cannot see, and
  # a gcroots/auto registration can disappear on its own.  Prove visibility with
  # nix before calling the set published, and let a failed proof fail the run so
  # the set is not stamped.
  if [ "$fail" -eq 0 ]; then
    bash "$SCRIPT_ROOT/tools/gc-roots.sh" verify "${SET}-" || fail=1
  fi
  if [ "$fail" -eq 0 ]; then
    echo "build-systems: set '$SET' — ${#HOSTS[@]} platforms built, rooted, and published"
    # Deploy proof (see header): only this machine knows the set built, rooted,
    # and got cache-served, so only this machine may mint the built-systems tag.
    # One tag per set — older tags this set pushed are superseded, and a push
    # failure is loud but non-fatal: the roots still protect the cache, and
    # scripts/reconcile.sh retries the tag every night.
    if [ "${PUSH_TAG:-1}" = "1" ] && [ -n "$sha" ]; then
      TAG_REMOTE="${TAG_REMOTE:-ssh://git@git.pleunetowne.com:2223/mitchpleune/nixflakes.git}"
      # The deploy workflow triggers on main pushes AND built-systems-* tag
      # pushes, gated on proof: deploys only main's tip, only when a tag
      # points at the tip (FF merge) or at a same-tree commit (rebase merge).
      # A PR-head tag push fires once and skips as "not on main".  One name
      # for every set — the set name is provenance, the proof gate is the gate.
      tag="built-systems-$SET-$(date -u +%Y%m%dT%H%M%SZ)"
      for t in $(awk -v s="$SET" -F'\t' '$1==s {print $3}' "$STATE/tags.tsv" 2>/dev/null); do
        git push "$TAG_REMOTE" ":refs/tags/$t" >/dev/null 2>&1 \
          && echo "build-systems/$SET: superseded tag $t deleted" \
          || echo "build-systems/$SET: could not delete superseded tag $t (reconcile retries)"
      done
      if git push "$TAG_REMOTE" "$sha:refs/tags/$tag" 2>&1; then
        awk -v s="$SET" -F'\t' '$1!=s' "$STATE/tags.tsv" 2>/dev/null > "$STATE/tags.tsv.new" || true
        printf '%s\t%s\t%s\n' "$SET" "$sha" "$tag" >> "$STATE/tags.tsv.new"
        mv "$STATE/tags.tsv.new" "$STATE/tags.tsv"
        echo "build-systems/$SET: tagged $tag -> $sha"
      else
        echo "build-systems: TAG-PUSH-FAILED for $sha — roots protect it but the deploy pipeline cannot see it; reconcile retries"
      fi
    fi
  else
    echo "build-systems: set '$SET' — root commit or visibility failed on at least one host — staged roots kept"
  fi

# The set is protected now, so roots that no live set references are dead weight
# (a root is a promise, not a log).  Only a full-fleet sweep may prune, and even
# then pruning is advisory: a sweep that built and rooted is a success even when
# the prune cannot decide, and stale heavy-* roots are reported rather than
# dropped — see tools/gc-roots.sh.
if [ "$full_set" -eq 1 ]; then
  # Prune in this set's scope only: roots belonging to another set (an open PR,
  # a pinned revision) are that set's promise, not this run's garbage.
  bash "$SCRIPT_ROOT/tools/gc-roots.sh" prune "${SET}-" || echo "build-systems: prune reported a problem (non-fatal)"
else
  echo "build-systems: partial host list — skipping prune (hosts outside this run keep their roots)"
fi
else
  echo "build-systems: set '$SET' had failures — staged roots kept, old closures still protected"
fi

# A --rev run only earns its stamp when the whole set built and was committed:
# stamping a partial sweep would make the next tick skip work it still owes.
if [ -n "${sha:-}" ] && [ "$fail" -eq 0 ]; then
  echo "$sha" > "$stamp" && echo "build-systems/$SET: stamped $sha"
fi
exit "$fail"
