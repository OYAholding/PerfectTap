#!/usr/bin/env bash
# PerfectTap art export (1.2.1, plan §3.2). macOS only (sips). Local, no network.
#
#   design/art/masters/<id>.png   1024x1024 PNG master, no text (raster assets)
#   design/art/vector/<id>.svg    SVG source (vector assets)
#     ->  ios/PerfectTap/Assets.xcassets/Art/<group>/<id>.imageset
#
# Raster: @2x / @3x PNGs at the pixel sizes in docs/art/manifest.json
#         (avatars 256 / 384; others display_size x2 / x3), resized with sips.
# Vector: the SVG is copied as a single-scale universal image with
#         "preserves-vector-representation" (Xcode 12+ / iOS 13+ render SVG natively).
#         With --pdf and `rsvg-convert` installed (brew install librsvg) a vector PDF
#         is written instead. sips cannot rasterise or convert SVG, so there is no
#         sips path for vectors.
#
# Exporting is NOT approval. Status stays as recorded in the manifest. An exported
# imageset whose asset is not `approved` fails scripts/art/validate_manifest.py (CI
# release gate). Approve first (docs/art/ART_PROVENANCE.md + manifest + ArtCatalog.swift),
# or export locally for review and do not commit the imageset.
#
# Usage:
#   scripts/art/export.sh [--dry-run] [--pdf] <asset_id> [<asset_id> ...]
#   scripts/art/export.sh [--dry-run] [--pdf] --all     # every id that has a master / SVG
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MANIFEST="$ROOT/docs/art/manifest.json"
MASTERS="$ROOT/design/art/masters"
VECTORS="$ROOT/design/art/vector"
ART="$ROOT/ios/PerfectTap/Assets.xcassets/Art"

DRY=0; PDF=0; ALL=0; IDS=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --pdf) PDF=1 ;;
    --all) ALL=1 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *) IDS+=("$arg") ;;
  esac
done

command -v sips >/dev/null || { echo "sips not found (macOS only)" >&2; exit 2; }
[[ -f "$MANIFEST" ]] || { echo "missing $MANIFEST" >&2; exit 2; }
if (( PDF )) && ! command -v rsvg-convert >/dev/null; then
  echo "--pdf needs rsvg-convert (brew install librsvg); without --pdf the SVG is copied as-is" >&2; exit 2
fi

# id -> "group kind px2 px3" (px empty for vectors), straight from the manifest.
lookup() {
  python3 - "$MANIFEST" "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
a = next((a for a in m["assets"] if a["id"] == sys.argv[2]), None)
if a is None:
    sys.exit(1)
e = a["export_sizes"]
print(a["group"], a["kind"], e.get("@2x", ""), e.get("@3x", ""))
PY
}

if (( ALL )); then
  shopt -s nullglob
  for f in "$MASTERS"/*.png "$VECTORS"/*.svg; do b="$(basename "$f")"; IDS+=("${b%.*}"); done
  shopt -u nullglob
fi
(( ${#IDS[@]} )) || { echo "nothing to export (pass asset ids or --all)" >&2; exit 2; }

run() { if (( DRY )); then echo "  [dry-run] $*"; else "$@"; fi; }

folder_contents() {  # group folders never provide a namespace: image name == asset id
  local dir="$1"
  [[ -f "$dir/Contents.json" ]] && return 0
  run mkdir -p "$dir"
  (( DRY )) || printf '{\n  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  },\n  "properties" : {\n    "provides-namespace" : false\n  }\n}\n' > "$dir/Contents.json"
}

status=0
for id in "${IDS[@]}"; do
  if ! read -r group kind px2 px3 < <(lookup "$id"); then
    echo "SKIP $id: not in docs/art/manifest.json" >&2; status=1; continue
  fi
  out="$ART/$group/$id.imageset"
  echo "$id ($group, $kind) -> ${out#$ROOT/}"
  case "$kind" in
    raster)
      src="$MASTERS/$id.png"
      [[ -f "$src" ]] || { echo "  missing master $src" >&2; status=1; continue; }
      w=$(sips -g pixelWidth "$src" | awk '/pixelWidth/ {print $2}')
      h=$(sips -g pixelHeight "$src" | awk '/pixelHeight/ {print $2}')
      if [[ "$w" != 1024 || "$h" != 1024 ]]; then
        echo "  master must be 1024x1024 PNG, got ${w}x${h}" >&2; status=1; continue
      fi
      folder_contents "$ART"; folder_contents "$ART/$group"
      run mkdir -p "$out"
      run sips -s format png -z "$px2" "$px2" "$src" --out "$out/$id@2x.png" >/dev/null
      run sips -s format png -z "$px3" "$px3" "$src" --out "$out/$id@3x.png" >/dev/null
      (( DRY )) || cat > "$out/Contents.json" <<JSON
{
  "images" : [
    { "idiom" : "universal", "scale" : "1x" },
    { "filename" : "$id@2x.png", "idiom" : "universal", "scale" : "2x" },
    { "filename" : "$id@3x.png", "idiom" : "universal", "scale" : "3x" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
      ;;
    vector)
      src="$VECTORS/$id.svg"
      [[ -f "$src" ]] || { echo "  missing vector $src" >&2; status=1; continue; }
      folder_contents "$ART"; folder_contents "$ART/$group"
      run mkdir -p "$out"
      if (( PDF )); then file="$id.pdf"; run rsvg-convert -f pdf -o "$out/$file" "$src"
      else file="$id.svg"; run cp "$src" "$out/$file"; fi
      (( DRY )) || cat > "$out/Contents.json" <<JSON
{
  "images" : [
    { "filename" : "$file", "idiom" : "universal" }
  ],
  "info" : { "author" : "xcode", "version" : 1 },
  "properties" : { "preserves-vector-representation" : true }
}
JSON
      ;;
    *)
      echo "  kind $kind is not exported (procedural)" >&2 ;;
  esac
done

echo "Done. Next: python3 scripts/art/validate_manifest.py (fails while an exported asset is not approved)."
exit $status
