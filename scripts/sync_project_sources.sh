#!/usr/bin/env bash
# Sync the working sources in src/ into the copies the Vivado project holds
# because it was created with `-copy_to`.
#
# Why this exists: with `-copy_to`, build/HBMController/HBMController.srcs/
# contains COPIES, not links. Editing src/ and relaunching the simulation runs
# the OLD code, silently. Vivado also rewrites some copies with CRLF, so a
# plain `cmp` calls almost every file different; this script compares the code
# (ignoring line endings, trailing blanks and runs of blanks) and tells you
# which files really differ before copying.
#
#   scripts/sync_project_sources.sh -n    dry run: only say what differs
#   scripts/sync_project_sources.sh       copy src/ over the project copies
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRCS="$ROOT/build/HBMController/HBMController.srcs"
DRY=0
[ "${1:-}" = "-n" ] && DRY=1
[ -d "$SRCS" ] || { echo "no project in $SRCS"; exit 1; }

norm() { sed 's/\r$//; s/[ \t]*$//; s/[ \t]\+/ /g' "$1"; }

real=0; cosm=0; same=0; orph=0
while IFS= read -r dst; do
    base=$(basename "$dst")
    src=$(find "$ROOT/src" -name "$base" -type f | head -1)
    if [ -z "$src" ]; then
        echo "  ORPHAN     $base   (in the project, not in src/ - Vivado compiles it anyway)"
        orph=$((orph+1)); continue
    fi
    if diff -q <(norm "$dst") <(norm "$src") >/dev/null; then
        if cmp -s "$dst" "$src"; then same=$((same+1)); else cosm=$((cosm+1)); fi
    else
        echo "  DIFFERENT  $base"
        real=$((real+1))
    fi
    [ "$DRY" = "0" ] && cp "$src" "$dst"
done < <(find "$SRCS" \( -name "*.sv" -o -name "*.svh" \) -type f)

echo
echo "real code differences: $real   formatting only: $cosm   identical: $same   orphans: $orph"
if [ "$DRY" = "1" ]; then
    echo "(dry run: nothing copied)"
else
    echo "copied every file of src/ over the project copies."
fi
echo
echo -n "CAS arbiter mode now in the project: "
grep -h "P_CAS_SKIP_EMPTY_ROUND *=" "$SRCS/sources_1/hbm_controller.svh" \
  | sed 's/.*= *\([01]\).*/\1/' \
  | sed 's/^0$/0 = original arbiter, predictable (v2.0-A)/; s/^1$/1 = work-conserving, no empty rounds (v2.0-B)/'
exit 0
