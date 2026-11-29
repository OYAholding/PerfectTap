#!/bin/sh
# Renders the original SVG fallbacks (design/cosmetics/fallback-svg/<id>.svg) to
# transparent 1024×1024 PNG masters (design/cosmetics/fallback-masters/<id>.png).
#
# Usage (repo root):  sh scripts/cosmetics/render_fallback_svgs.sh [id ...]
#
# Renderer: local Google Chrome / Chromium in headless mode with a transparent
# default background (no network: the SVGs reference nothing external). A
# throw-away profile under $TMPDIR is used, never the user's Chrome profile.
# Alpha is verified afterwards by `import_masters.swift --check`.
set -eu

SRC=design/cosmetics/fallback-svg
OUT=design/cosmetics/fallback-masters
[ -d "$SRC" ] || { echo "run from the repository root" >&2; exit 2; }

CHROME=${CHROME:-}
if [ -z "$CHROME" ]; then
  for c in "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
           "/Applications/Chromium.app/Contents/MacOS/Chromium" \
           "$(command -v chromium 2>/dev/null || true)" "$(command -v google-chrome 2>/dev/null || true)"; do
    if [ -n "$c" ] && [ -x "$c" ]; then CHROME=$c; break; fi
  done
fi
[ -n "$CHROME" ] || { echo "no Chrome/Chromium found; set CHROME=/path/to/chrome" >&2; exit 2; }

PROFILE=$(mktemp -d "${TMPDIR:-/tmp}/pt-svg-render.XXXXXX")
trap 'rm -rf "$PROFILE"' EXIT
mkdir -p "$OUT"

if [ $# -gt 0 ]; then IDS="$*"; else IDS=$(cd "$SRC" && ls *.svg | sed 's/\.svg$//'); fi
for id in $IDS; do
  svg="$(pwd)/$SRC/$id.svg"
  [ -f "$svg" ] || { echo "missing $svg" >&2; exit 2; }
  "$CHROME" --headless --disable-gpu --no-first-run --no-default-browser-check \
    --user-data-dir="$PROFILE" --hide-scrollbars --force-device-scale-factor=1 \
    --default-background-color=00000000 --window-size=1024,1024 \
    --screenshot="$(pwd)/$OUT/$id.png" "file://$svg" >/dev/null 2>&1
  echo "rendered $OUT/$id.png ($(wc -c < "$OUT/$id.png" | tr -d ' ') bytes)"
done
