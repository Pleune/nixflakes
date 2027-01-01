#!/usr/bin/env bash
# Acceptance gate for a built set — run from the SET's tree (the checkout whose
# toplevels the set protected).  Usage: acceptance-suite.sh [host ...]
#
# Platforms with an acceptance check: matrix notes paperless nextcloud git
# jellyfin immich.  Each check boots the platform's production config in QEMU
# and asserts units + web endpoints; one at a time (8GB ceiling, never two VM
# tests concurrently).
#
# A host whose toplevel store path is already recorded green in the ledger is
# skipped: store paths are content hashes, so an unchanged closure does not
# need re-testing (this makes nightly re-runs on an untouched tree free while
# every new closure is proven before it earns a built-systems tag).
#
# Exit non-zero if any check failed — callers retract the set's deploy tag on
# red (the roots stay: protection is still honest, the proof is not).
set -u
CHECKS=(matrix notes paperless nextcloud git jellyfin immich)
LEDGER="${ACCEPTANCE_LEDGER:-${HOME:?HOME must be set}/.local/state/nixflakes/acceptance-tested.tsv}"
mkdir -p "$(dirname "$LEDGER")" 2>/dev/null || true

HOSTS=("$@")
[ "${#HOSTS[@]}" -eq 0 ] && HOSTS=("${CHECKS[@]}")

fail=0
green=0
for h in "${HOSTS[@]}"; do
  case " ${CHECKS[*]} " in *" $h "*) ;; *) echo "acceptance: '$h' has no acceptance check — skipped"; continue ;; esac
  p=$(nix eval --accept-flake-config --raw ".#nixosConfigurations.$h.config.system.build.toplevel.outPath" 2>/dev/null) \
    || { echo "acceptance/$h: toplevel eval failed — counted as fail"; fail=1; continue; }
  if awk -F'\t' -v h="$h" -v p="$p" '$1==h && $2==p && $3=="green"' "$LEDGER" 2>/dev/null | grep -q .; then
    echo "acceptance/$h: $p already tested green — skipped"
    green=$((green + 1))
    continue
  fi
  echo "acceptance/$h: running qemu acceptance check…"
  if nix build --accept-flake-config --no-update-lock-file --no-link \
       ".#checks.x86_64-linux.$h" > "$LEDGER.$h.out" 2>&1; then
    printf '%s\t%s\tgreen\t%s\n' "$h" "$p" "$(date -u +%FT%TZ)" >> "$LEDGER"
    rm -f "$LEDGER.$h.out"
    echo "acceptance/$h: GREEN ($p)"
    green=$((green + 1))
  else
    printf '%s\t%s\tred\t%s\n' "$h" "$p" "$(date -u +%FT%TZ)" >> "$LEDGER"
    echo "acceptance/$h: FAIL ($p) — driver log tail:"
    tail -25 "$LEDGER.$h.out"
    fail=1
  fi
done

echo "acceptance suite: $green/${#CHECKS[@]} platform checks green (ledger: $LEDGER)"
exit "$fail"
