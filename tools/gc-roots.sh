#!/usr/bin/env bash
# GC roots for the fleet substitute cache.
#
# The buildvm store IS the cache: weekly GC runs, so every published closure
# needs a root or it vanishes (mid-build too: paths finished early in a long
# build have no referrer and vanish, failing the build's own dependency
# checks — this is what wiped torch/ort on 2026-12-31). These roots are the
# durable protection and the ledger of "what the cache promises to keep".
#
# Usage:
#   gc-roots.sh acquire <name> <store-path>   # staged root (<name>.new),
#                                             # call as soon as the path exists
#   gc-roots.sh commit  <name>                # atomically promote <name>.new
#                                             # over the live root, dropping the
#                                             # previous closure's protection only
#                                             # after the new one is fully built
#   gc-roots.sh verify                        # ask nix which roots it actually
#                                             # sees; re-register the ones it does
#                                             # not, fail if any stay unprotected
#   gc-roots.sh drop    <name>                # remove a live root
#   gc-roots.sh prune   [prefix ...]          # drop roots no live set references
#                                             # (default prefixes: current- update-;
#                                             # PRUNE_DRY_RUN=1 to report, PRUNE_HEAVY=1
#                                             # to drop stale heavy-* too)
#   gc-roots.sh list                          # live roots + their targets
#
# Roots live in $GC_ROOTS_DIR (default ~/.local/state/nix/gcroots/nixflakes) as
# nix-store --add-root symlinks.  --add-root does two things: writes the link, and
# registers it under /nix/var/nix/gcroots/auto pointing at the *link file*.  That
# registrar is what actually protects the closure, and it is why links written
# outside the scanned tree still show up in `nix-store --gc --print-roots` and
# still hold their paths (proven on nix 2.36 daemon mode).
#
# --add-root is the only mechanism, and the builder's state dir the only location:
# the daemon never creates intermediate directories, so an --add-root path under
# /nix/var/nix/gcroots/ fails Permission denied unless root pre-creates one — and
# pre-creating means a tmpfiles rule in the platform, a generation-coupled folder
# the cache does not need.  ~/.local/state is daemon-writable, survives generation
# switches, and is created here, so no platform config is involved at all.
#
# What the registrar cannot cover, and why the commands below exist: a symlink
# placed by hand (no --add-root) protects nothing; the entry points at a *file*,
# so deleting or moving the link leaves a dangling entry that `list` still reports
# as healthy — `commit` re-registers for exactly that reason; and registration is
# *transient*: nix prunes stale entries out of gcroots/auto whenever it scans
# roots — even `nix-store --gc --print-roots`, which collects nothing, drops them
# — so an entry can vanish for reasons we cannot observe.  `verify` therefore asks
# nix which roots it actually sees rather than trusting the files on disk, and
# re-registers any it does not.
set -euo pipefail

ROOTS_DIR="${GC_ROOTS_DIR:-${HOME:?HOME must be set}/.local/state/nix/gcroots/nixflakes}"
mkdir -p "$ROOTS_DIR"

cmd="${1:-list}"
case "$cmd" in
  acquire)
    name="$2"; path="$3"
    [[ -e "$path" ]] || { echo "gc-roots: $path does not exist" >&2; exit 1; }
    rm -f "$ROOTS_DIR/$name.new"
    # nix >= 2.36 treats --add-root as a modifier of --realise and dropped
    # --registrar; on an already-valid path this just writes the root link
    # (via the daemon) and registers it under /nix/var/nix/gcroots/auto.
    nix-store --realise "$path" --add-root "$ROOTS_DIR/$name.new" >/dev/null
    echo "gc-roots: staged $name -> $path"
    ;;
  commit)
    name="$2"
    [[ -L "$ROOTS_DIR/$name.new" ]] || { echo "gc-roots: no staged root for $name" >&2; exit 1; }
    target="$(readlink -f "$ROOTS_DIR/$name.new")"
    # Register the new closure under the live name first.  nix's auto-root
    # points at the *file* you handed --add-root, so renaming a staged link
    # would leave the entry dangling and the closure unprotected; and the
    # staged link stays in place until the live entry exists, so there is no
    # window where nothing protects the new closure.
    nix-store --realise "$target" --add-root "$ROOTS_DIR/$name" >/dev/null
    rm -f "$ROOTS_DIR/$name.new"
    echo "gc-roots: committed $name -> $(readlink -f "$ROOTS_DIR/$name")"
    ;;
  drop)
    # Name OR prefix: `drop pr62-` retires a whole set (reconcile.sh does this),
    # and staged links (<name>.new) are swept too — a staged link left behind
    # would be re-committed by nobody and dangles its auto entry.
    prefix="$2"
    dropped=0
    for link in "$ROOTS_DIR/$prefix"*; do
      [[ -e "$link" || -L "$link" ]] || continue
      rm -f "$link"
      dropped=$((dropped + 1))
    done
    if [ "$dropped" -eq 0 ]; then
      echo "gc-roots: nothing matches '$prefix' in $ROOTS_DIR" >&2
      exit 1
    fi
    echo "gc-roots: dropped $dropped link(s) matching '$prefix'"
    ;;
  prune)
    # A root is a promise — "the cache keeps this closure".  A root no live set
    # references promises nothing and only pins dead weight; a root whose target
    # has vanished is worse than no root, because the --add-root auto entry it
    # registered is now dangling and `list` still shows it as healthy.
    #
    # Default scope is conservative on purpose: heavy-* roots are expensive to
    # rebuild (torch, rustc) and are not necessarily referenced by a toplevel's
    # closure — a disk image is its own derivation — so they are only reported,
    # never dropped, unless PRUNE_HEAVY=1 says so explicitly.
    prefixes=("${@:2}")
    [ "${#prefixes[@]}" -gt 0 ] || prefixes=(current- update-)
    # The prefix list is the *scope*, not just the source of live closures: a
    # root outside the scope is another set's promise, and dropping it here
    # undoes work this run never built — an ad-hoc set swept while `current-`
    # still held the previous revision used to delete its own fresh roots.
    # heavy-* is always in scope but report-only (see above), and it is kept
    # out of the live set on purpose: if a heavy root counted as live, the
    # stale report could never fire.
    live_prefixes=("${prefixes[@]}")
    scope=("heavy-" "${prefixes[@]}")
    live="$(mktemp)"
    trap 'rm -f "$live"' EXIT
    for link in "$ROOTS_DIR"/*; do
      [[ -L "$link" ]] || continue
      name="$(basename "$link")"
      for pre in "${live_prefixes[@]}"; do
        [[ "$name" == "$pre"* ]] || continue
        target="$(readlink -f "$link")"
        [[ -e "$target" ]] || continue
        nix-store --query --requisites "$target" >>"$live" 2>/dev/null || true
        [[ -e "$target/derivation" ]] &&
          nix-store --query --requisites "$target/derivation" >>"$live" 2>/dev/null || true
      done
    done
    if [[ ! -s "$live" ]]; then
      echo "gc-roots: prune — no live '${prefixes[*]}' roots, refusing to drop everything" >&2
      exit 1
    fi
    dropped=0
    stale_heavy=0
    in_scope=0
    for link in "$ROOTS_DIR"/*; do
      [[ -L "$link" ]] || continue
      name="$(basename "$link")"
      [[ "$name" == *.new ]] && continue
      scope=0
      for pre in "${scope[@]}"; do
        if [[ "$name" == "$pre"* ]]; then scope=1; fi
      done
      [[ "$scope" == 1 ]] || continue
      in_scope=$((in_scope + 1))
      target="$(readlink -f "$link")"
      if [[ ! -e "$target" ]]; then
        reason="target missing"
      elif ! grep -Fxq "$target" "$live"; then
        reason="outside every live set's closure"
      else
        continue
      fi
      if [[ "$name" == heavy-* && "${PRUNE_HEAVY:-0}" != "1" ]]; then
        stale_heavy=$((stale_heavy + 1))
        echo "gc-roots: stale heavy root kept (rebuild is expensive) — $name -> $target"
        continue
      fi
      if [[ "${PRUNE_DRY_RUN:-0}" == "1" ]]; then
        echo "gc-roots: prune would drop $name ($reason)"
      else
        rm -f "$link"
        echo "gc-roots: pruned $name ($reason)"
      fi
      dropped=$((dropped + 1))
    done
    echo "gc-roots: pruned $dropped of $in_scope root(s) in scope (${prefixes[*]} + heavy-); $stale_heavy heavy root(s) reported only"
    ;;
  verify)
    # Protection is nix's view of the roots, not our file listing.  Ask nix
    # which roots it can see and re-register the ones it cannot; a root that
    # stays invisible is an unprotected closure in a store that gets collected.
    # Scope mirrors prune (default current- update-): roots outside those sets
    # are reported, not repaired, because prune deliberately leaves stale
    # heavy-* links in place — and an unregistered link is a promise nix will
    # break at the next collection, so saying so out loud is the point.
    prefixes=("${@:2}")
    [ "${#prefixes[@]}" -gt 0 ] || prefixes=(current- update-)
    seen="$(mktemp)"
    trap 'rm -f "$seen"' EXIT
    nix-store --gc --print-roots >"$seen" 2>/dev/null || {
      echo "gc-roots: verify — nix-store --gc --print-roots failed; cannot prove anything" >&2
      exit 1
    }
    missing=0
    unmanaged=0
    for link in "$ROOTS_DIR"/*; do
      [[ -L "$link" ]] || continue
      name="$(basename "$link")"
      [[ "$name" == *.new ]] && continue
      target="$(readlink -f "$link")"
      scoped=0
      for pre in "${prefixes[@]}"; do
        [[ "$name" == "$pre"* ]] && scoped=1
      done
      if [[ ! -e "$target" ]]; then
        echo "gc-roots: verify — $name points at nothing ($target)" >&2
        missing=$((missing + 1))
        continue
      fi
      if grep -Fq "\"$link\"" "$seen"; then
        continue
      fi
      if [[ "$scoped" != 1 ]]; then
        echo "gc-roots: verify — $name is not registered (outside the checked sets; nix will collect it)"
        unmanaged=$((unmanaged + 1))
        continue
      fi
      echo "gc-roots: verify — $name is not visible to nix, re-registering"
      nix-store --realise "$target" --add-root "$link" >/dev/null || true
      nix-store --gc --print-roots >"$seen" 2>/dev/null || true
      if ! grep -Fq "\"$link\"" "$seen"; then
        echo "gc-roots: verify — $name still invisible after re-registering" >&2
        missing=$((missing + 1))
      fi
    done
    if [ "$missing" -gt 0 ]; then
      echo "gc-roots: verify — $missing root(s) unprotected" >&2
      exit 1
    fi
    echo "gc-roots: verify — every '${prefixes[*]}' root is visible to the garbage collector ($unmanaged outside the checked sets left alone)"
    ;;
  list)
    for link in "$ROOTS_DIR"/*; do
      [[ -L "$link" ]] || continue
      printf '%-24s %s\n' "$(basename "$link")" "$(readlink -f "$link")"
    done
    ;;
  *)
    echo "usage: gc-roots.sh {acquire|commit|verify|drop|prune|list} [name|prefix] [path]" >&2
    exit 1
    ;;
esac
