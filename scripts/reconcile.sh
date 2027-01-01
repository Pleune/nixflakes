#!/usr/bin/env bash
# reconcile.sh — mirror GC roots against built-systems tags, both directions.
#
# A root promises the cache still serves a revision; a built-systems-* tag
# promises CI may deploy it.  One without the other is a lie, so run this after
# the nightly sweep (or any PR build) and it enforces both directions:
#
# Roots — drop sets no longer worth protecting:
#   maintip-*            legacy name, superseded by the current-* set
#   pr<N> merged/closed  dropped — main has moved on and the revision is no
#                        longer a deployable target.  Kept only while the PR
#                        head IS main's tip and current-* has not rebuilt it
#                        yet (no protection gap for what the cache serves).
#   pr<N> head moved     the stale set's revision is dead; the rebuild is the
#                        next sweep's job, not this script's
#   update               stale when its recorded sha no longer matches the open
#                        flake-update PR head (or the branch is gone); kept
#                        while its sha IS main's tip and current-* has not
#                        covered it yet
#   heavy-* inside a live toplevel's closure  the toplevel root pins the same
#                        paths; the heavy root only pins disk space
# Sets this script cannot classify (unknown names) are left alone.
#
# Tags — mirror the surviving roots:
#   tag whose commit has no live root   -> delete upstream
#   live set with no tag at its sha     -> push built-systems-<set>-<UTC ts>
# tags.tsv (set<TAB>sha<TAB>tag), written by build-systems.sh, is the sha
# ledger; build stamps are the fallback.  Failures are loud, not fatal: roots
# still protect the cache even when the remote refuses a tag, and every run
# retries.  DRY_RUN=1 reports decisions without touching roots or the remote.
set -uo pipefail
SCRIPT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export GC_ROOTS_DIR="${GC_ROOTS_DIR:-${HOME:?HOME must be set}/.local/state/nix/gcroots/nixflakes}"
GC="$SCRIPT_ROOT/tools/gc-roots.sh"
STATE="${PUBLISH_STATE_DIR:-/var/lib/nix-drv-publish}"
REPO_READ="${REPO:-https://git.pleunetowne.com/mitchpleune/nixflakes.git}"
API="${API:-https://git.pleunetowne.com/api/v1/repos/mitchpleune/nixflakes}"
TAG_REMOTE="${TAG_REMOTE:-ssh://git@git.pleunetowne.com:2223/mitchpleune/nixflakes.git}"
DRY_RUN="${DRY_RUN:-0}"
FLEET="git immich nextcloud notes llm jump nas git-runner1"

note() { echo "reconcile: $*"; }

# --- roots, grouped by set -----------------------------------------------------
declare -A SET_PATHS=()   # set -> space-separated toplevel outPaths
declare -A SET_HOSTS=()   # set -> hosts it covers (names minus -toplevel)
while read -r name target; do
  [ -n "$name" ] || continue
  for h in $FLEET; do
    case "$name" in
      *-$h-toplevel)
        set="${name%-$h-toplevel}"
        SET_PATHS["$set"]="${SET_PATHS[$set]:-} $target"
        SET_HOSTS["$set"]="${SET_HOSTS[$set]:-} $h"
        break ;;
    esac
  done
done < <(bash "$GC" list 2>/dev/null)

set_sha() {  # recorded commit for a set: tags.tsv ledger, else the build stamp
  local s
  s="$(awk -v s="$1" -F'\t' '$1==s {print $2; exit}' "$STATE/tags.tsv" 2>/dev/null)"
  [ -n "$s" ] || s="$(cat "$STATE/stamps/$1" 2>/dev/null || echo '')"
  echo "$s"
}

drop_set() {  # drop_set <set> <reason>
  note "drop set '$1' ($2)"
  unset "SET_PATHS[$1]" "SET_HOSTS[$1]"   # a dropped set must not count as live
                                         # afterwards (no tag may be minted for it)
  [ "$DRY_RUN" = "1" ] && return 0
  bash "$GC" drop "$1-" || note "WARNING: gc-roots drop failed for '$1-'"
}

covered_by() {  # covered_by <set> <other_set>: every path of <set> is rooted by <other>
  local val
  [ -n "${SET_PATHS[$2]:-}" ] || return 1
  for val in ${SET_PATHS[$1]}; do
    case " ${SET_PATHS[$2]} " in *" $val "*) ;; *) return 1 ;; esac
  done
}

pr_state() {  # <n> -> open|merged|closed|unknown (API; unauthenticated is fine on a public repo)
  python3 - "$API" "$1" <<'PY' 2>/dev/null || echo unknown
import json, sys, urllib.request
try:
    with urllib.request.urlopen(f"{sys.argv[1]}/pulls/{sys.argv[2]}", timeout=30) as r:
        print(json.load(r).get("state") or "unknown")
except Exception:
    print("unknown")
PY
}

head_of() { git ls-remote "$REPO_READ" "refs/pull/$1/head" 2>/dev/null | cut -f1; }

main_tip="$(git ls-remote "$REPO_READ" refs/heads/main 2>/dev/null | cut -f1)"

# --- root decisions ------------------------------------------------------------
if [ -n "${SET_PATHS[maintip]:-}" ] && [ -n "${SET_PATHS[current]:-}" ]; then
  drop_set maintip "legacy name superseded by current-*"
fi

for name_set in "${!SET_HOSTS[@]}"; do
  case "$name_set" in
    pr*)
      n="${name_set#pr}"
      st="$(pr_state "$n")"
      head="$(head_of "$n")"
      sha="$(set_sha "$name_set")"
      case "$st" in
        open)
          if [ -n "$head" ] && [ -n "$sha" ] && [ "$sha" != "$head" ]; then
            drop_set "$name_set" "PR #$n head moved ($sha -> $head); next sweep rebuilds it"
          fi ;;
        merged|closed)
          # A merged/closed PR's revision is no longer a deploy target — the
          # deploy pipeline follows main — so the set can go.  The one case to
          # keep: the PR head IS main's tip (FF merge, current-* not rebuilt
          # yet), where its roots are the only protection of what the cache
          # serves until the sweep builds the tip as `current`.
          if [ -n "$sha" ] && [ "$sha" = "$main_tip" ] && ! covered_by "$name_set" current; then
            note "keep '$name_set': PR #$n merged and its sha IS main's tip — protects it until current-* rebuilds"
          else
            drop_set "$name_set" "PR #$n $st — main moved on (tip=$main_tip), the revision is no longer deployable"
          fi ;;
        *)
          note "keep '$name_set': PR #$n state unknown (API unreachable) — keeping the promise" ;;
      esac ;;
    update)
      target="$(python3 - "$API" <<'PY' 2>/dev/null
import json, sys, urllib.request
try:
    with urllib.request.urlopen(f"{sys.argv[1]}/pulls?state=open&limit=100", timeout=30) as r:
        for pr in json.load(r):
            if pr.get("base", {}).get("ref") == "flake-update":
                print(pr.get("head", {}).get("sha", "")); break
except Exception:
    pass
PY
)"
      [ -n "$target" ] || target="$(git ls-remote "$REPO_READ" refs/heads/flake-update 2>/dev/null | cut -f1)"
      sha="$(set_sha update)"
      if [ -n "$target" ] && [ -n "$sha" ] && [ "$sha" != "$target" ]; then
        drop_set update "flake-update head moved ($sha -> $target); next sweep rebuilds it"
      elif [ -z "$target" ]; then
        if [ -n "$sha" ] && [ "$sha" = "$main_tip" ] && ! covered_by update current; then
          note "keep 'update': its sha IS main's tip — protects it until current-* rebuilds"
        else
          drop_set update "no open flake-update PR or branch — the revision is no longer deployable"
        fi
      fi ;;
  esac
done

# heavy roots covered by a live toplevel closure are redundant pins.  chunk-build
# acquires them as staged heavy-<pkg>.new links and nobody commits them, so the
# glob covers staged files too.
toplevels="$(bash "$GC" list 2>/dev/null | awk '$1 ~ /-toplevel$/ {print $1"|"$2}')"
for f in "$GC_ROOTS_DIR"/heavy-*; do
  [ -e "$f" ] || continue
  tgt="$(readlink -f "$f" 2>/dev/null || true)"
  case "$tgt" in /nix/store/*) ;; *) continue ;; esac
  hit=""
  while IFS='|' read -r tname tpath; do
    [ -n "$tpath" ] || continue
    if nix-store --query --requisites "$tpath" 2>/dev/null | grep -qx "$tgt"; then hit="$tname"; break; fi
  done <<< "$toplevels"
  if [ -n "$hit" ]; then
    note "drop heavy root $(basename "$f") (inside $hit's closure)"
    [ "$DRY_RUN" = "1" ] || rm -f "$f"
  fi
done

# --- tag mirror ----------------------------------------------------------------
live=""
for s in "${!SET_HOSTS[@]}"; do
  sha="$(set_sha "$s")"
  [ -n "$sha" ] && live="$live $s=$sha"
done

remote=""
SKIP_MIRROR=0
if ! remote="$(git ls-remote --tags "$TAG_REMOTE" 'refs/tags/built-systems-*' 2>/dev/null)"; then
  note "WARNING: could not list upstream built-systems tags — skipping tag mirror this run"
  SKIP_MIRROR=1
fi
remote_shas=""
while IFS=$'\t' read -r tsha tref; do
  [ -n "$tsha" ] || continue
  tag="${tref#refs/tags/}"
  case "$tag" in *'^{}') continue ;; esac
  remote_shas="$remote_shas $tsha"
  hit=0
  for kv in $live; do case "$kv" in *=$tsha) hit=1 ;; esac; done
  if [ "$hit" -eq 0 ]; then
    note "delete tag '$tag': commit $tsha has no live root"
    if [ "$DRY_RUN" != "1" ] && [ "$SKIP_MIRROR" != "1" ]; then
      git push "$TAG_REMOTE" ":refs/tags/$tag" >/dev/null 2>&1 \
        || note "TAG-DELETE-FAILED for $tag (retry next run)"
    fi
  fi
done <<< "$remote"

main_tip_mirror="$main_tip"
for kv in $live; do
  if [ "$SKIP_MIRROR" = "1" ]; then break; fi
  s="${kv%%=*}"; sha="${kv#*=}"
  case " $remote_shas " in *" $sha "*) continue ;; esac
  # One name for every set (same rule as build-systems.sh): tags TRIGGER the
  # deploy workflow alongside main pushes, gated on proof — a mirrored tag
  # on a PR-head set fires a run that skips instantly ("not on main"), which
  # is fine: tags and roots stay mirrored either way.
  tag="built-systems-$s-$(date -u +%Y%m%dT%H%M%SZ)"
  note "push tag '$tag' -> $sha (live set '$s' has no tag)"
  if [ "$DRY_RUN" != "1" ]; then
    if git push "$TAG_REMOTE" "$sha:refs/tags/$tag" 2>&1; then
      awk -v s="$s" -F'\t' '$1!=s' "$STATE/tags.tsv" 2>/dev/null > "$STATE/tags.tsv.new" || true
      printf '%s\t%s\t%s\n' "$s" "$sha" "$tag" >> "$STATE/tags.tsv.new"
      mv "$STATE/tags.tsv.new" "$STATE/tags.tsv"
    else
      note "TAG-PUSH-FAILED for $s@$sha (retry next run)"
    fi
  fi
done

# Surviving roots must be visible to the daemon — drops can leave dangling
# auto entries, and verify re-registers anything nix stopped seeing.
if [ "$DRY_RUN" != "1" ]; then
  bash "$GC" verify "" || note "WARNING: verify could not restore full visibility"
fi

if [ "${#SET_HOSTS[@]}" -gt 0 ]; then
  note "done: sets live = ${!SET_HOSTS[*]}"
else
  note "done: sets live = none"
fi
