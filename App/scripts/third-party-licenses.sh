#!/usr/bin/env bash
# Collects the license texts of the libraries built into the app into THIRD_PARTY_LICENSES.txt,
# which ships inside the app. Run it after changing a dependency, once a Mac build has fetched the packages.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECKOUTS="${1:-$ROOT_DIR/App/.build-mac/SourcePackages/checkouts}"
OUT="$ROOT_DIR/THIRD_PARTY_LICENSES.txt"
[[ -d "$CHECKOUTS" ]] || { echo "error: no package checkouts at $CHECKOUTS. Run make mac first." >&2; exit 1; }

# swift-syntax is left out: it only runs at build time, inside macros.
{
  echo "PaperVoice includes the third-party software below. Each part keeps its own license."
  cd "$CHECKOUTS"
  find . \( -path './swift-syntax' -o -path '*/.git' -o -path '*/Tests' \) -prune -o -type f \
    \( -iname 'LICENSE*' -o -iname '*-LICENSE*' -o -iname 'NOTICE*' -o -iname 'ACKNOWLEDGMENTS*' \) -print \
    | LC_ALL=C sort | while IFS= read -r file; do
      printf '\n%s\n%s\n%s\n\n' "$(printf '=%.0s' {1..78})" "${file#./}" "$(printf '=%.0s' {1..78})"
      cat "$file"
    done
  # picojson carries its BSD license only in the header's first comment.
  picojson="$(find . -name picojson.h -not -path '*/.git/*' | head -1)"
  if [[ -n "$picojson" ]]; then
    printf '\n%s\n%s\n%s\n\n' "$(printf '=%.0s' {1..78})" "${picojson#./}" "$(printf '=%.0s' {1..78})"
    sed '/\*\//q' "$picojson"
  fi
} > "$OUT"
echo "$OUT"
