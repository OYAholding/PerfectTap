#!/usr/bin/env python3
"""WCAG 2.x contrast table for PerfectTap 1.2.1 tokens (Wave 1 / A2).

Reads design/tokens/tokens.json, computes contrast ratios for the brand colours
and text alphas against the background tokens, prints a Markdown table and
writes the results back into the "contrast" key of tokens.json.

Usage:  python3 scripts/design/contrast.py [--check]
  --check  exit 1 if tokens.json's "contrast" block is out of date (no write).

Stdlib only. Semi-transparent foregrounds are alpha-composited over the
background first (sRGB, as rendered by UIKit/SwiftUI on an opaque surface).
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOKENS = ROOT / "design" / "tokens" / "tokens.json"


def hex_rgb(h):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def composite(fg, alpha, bg):
    return tuple(round(alpha * f + (1 - alpha) * b) for f, b in zip(fg, bg))


def rel_lum(rgb):
    def ch(c):
        c = c / 255
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    r, g, b = (ch(c) for c in rgb)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def ratio(a, b):
    la, lb = rel_lum(a), rel_lum(b)
    hi, lo = max(la, lb), min(la, lb)
    return (hi + 0.05) / (lo + 0.05)


def verdict(r):
    # AA normal text 4.5, AA large text (>=18pt regular / >=14pt bold) and
    # non-text UI components 3.0, AAA normal 7.0.
    return {
        "AA_text": r >= 4.5,
        "AA_large_or_ui": r >= 3.0,
        "AAA_text": r >= 7.0,
    }


def main():
    check = "--check" in sys.argv
    t = json.loads(TOKENS.read_text())
    c = t["color"]
    base = hex_rgb(c["background"]["base"]["value"])
    s1 = hex_rgb(c["background"]["surface1"]["value"])
    s2 = hex_rgb(c["background"]["surface2"]["value"])
    gold = hex_rgb(c["brand"]["gold"]["value"])
    orange = hex_rgb(c["brand"]["orange"]["value"])
    white = (255, 255, 255)
    on_brand = hex_rgb(c["text"]["onBrand"]["value"])

    def tok(path):
        node = c
        for k in path.split("."):
            node = node[k]
        rgb = hex_rgb(node["value"])
        return rgb, node.get("alpha", 1.0)

    pairs = []  # (label, fg_rgb, fg_alpha, bg_label, bg_rgb)
    bgs = [("base #0A0A0F", base), ("surface1", s1), ("surface2", s2)]
    fgs = [
        ("brand.gold #FABA42", gold, 1.0),
        ("brand.orange #FF8A1F", orange, 1.0),
        ("text.primary white", white, 1.0),
    ]
    for name in ("text.secondary", "text.tertiary", "status.success",
                 "status.error", "status.info", "gameplay_frozen.miss",
                 "gameplay_frozen.perfect"):
        rgb, a = tok(name)
        fgs.append((f"{name} {'#%02X%02X%02X' % rgb}" + (f" @{a}" if a < 1 else ""), rgb, a))
    # Current app alphas seen in the audit (white text at low opacity).
    for a in (0.45, 0.4, 0.35, 0.3, 0.25):
        fgs.append((f"current app: white @{a}", white, a))
    for fl, frgb, fa in fgs:
        for bl, brgb in bgs:
            pairs.append((fl, frgb, fa, bl, brgb))
    # Text on brand fills (CTA labels).
    pairs.append(("text.onBrand #0A0A0F", on_brand, 1.0, "fill brand.gold", gold))
    pairs.append(("text.onBrand #0A0A0F", on_brand, 1.0, "fill brand.orange", orange))
    pairs.append(("text.primary white", white, 1.0, "fill brand.gold", gold))
    pairs.append(("text.primary white", white, 1.0, "fill brand.orange", orange))
    # Gold vs orange (adjacent in gradients: decorative only).
    pairs.append(("brand.orange", orange, 1.0, "brand.gold", gold))

    rows = []
    for fl, frgb, fa, bl, brgb in pairs:
        eff = composite(frgb, fa, brgb) if fa < 1 else frgb
        r = ratio(eff, brgb)
        rows.append({"fg": fl, "bg": bl, "ratio": round(r, 2), **verdict(r)})

    md = ["| Foreground | Background | Ratio | AA text (4.5) | AA large / UI (3.0) | AAA (7.0) |",
          "|---|---|---|---|---|---|"]
    yn = lambda b: "pass" if b else "FAIL"
    for r in rows:
        md.append(f"| {r['fg']} | {r['bg']} | {r['ratio']:.2f}:1 | {yn(r['AA_text'])} | {yn(r['AA_large_or_ui'])} | {yn(r['AAA_text'])} |")
    print("\n".join(md))

    block = {"generatedBy": "scripts/design/contrast.py", "standard": "WCAG 2.x relative luminance; alpha composited over bg", "rows": rows}
    if check:
        if t.get("contrast") != block:
            print("\ncontrast block in tokens.json is OUT OF DATE", file=sys.stderr)
            sys.exit(1)
        return
    t["contrast"] = block
    TOKENS.write_text(json.dumps(t, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
