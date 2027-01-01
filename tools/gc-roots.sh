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
#   gc-roots.sh drop    <name>                # remove a live root
#   gc-roots.sh list                          # live roots + their targets
#
# Roots live in $GC_ROOTS_DIR (default /home/builder/cache-roots) as
# nix-store --add-root symlinks (registrar type), which nix-collect-garbage
# treats as absolute references.
set -euo pipefail

ROOTS_DIR="${GC_ROOTS_DIR:-/home/builder/cache-roots}"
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
    name="$2"
    rm -f "$ROOTS_DIR/$name" "$ROOTS_DIR/$name.new"
    echo "gc-roots: dropped $name"
    ;;
  list)
    for link in "$ROOTS_DIR"/*; do
      [[ -L "$link" ]] || continue
      printf '%-24s %s\n' "$(basename "$link")" "$(readlink -f "$link")"
    done
    ;;
  *)
    echo "usage: gc-roots.sh {acquire|commit|drop|list} [name] [path]" >&2
    exit 1
    ;;
esac
