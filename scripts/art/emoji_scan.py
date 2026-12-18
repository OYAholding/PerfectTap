#!/usr/bin/env python3
"""Decorative emoji scan for app UI (PerfectTap 1.2.1, plan §2 / §16.3, F B3-04).

Python 3 standard library only. REPORT-ONLY by default (exit 0): acceptance
criterion D10 / §16.3 ("CI emoji scan returns 0 in visible UI") cannot pass
inside Wave 2 because
  * every gated site keeps its emoji as the fallback until the art masters are
    approved (owner gate O3; ArtCatalog statuses are all `not-started`), and
  * the Revive emoji (ReviveModalView) is blocked on O4 + the gameplay gate (C-22).
These rows are listed as OPEN, never allow-listed. Run with --strict to enforce
D10 (exit 1 while anything is open): that is the release-time mode once O3/O4
are approved.

Categories:
  ungated   literal emoji or model-emoji render in UI code with no art gate
  gated     emoji kept only as the fallback of ArtImage / ArtText / AvatarView.orLegacy
            (disappears when the asset is approved)
  blocked   ReviveModalView (O4, C-22): B3 must not edit it
  data      emoji fields in model files (ids unchanged; used only as fallback data)
  allowed   share text (GameOverView ShareLink), log/print lines, user content
"""
from __future__ import annotations

import argparse
import os
import re
import sys

APP = "ios/PerfectTap"
EXCLUDE_DIRS = {"PerfectTapTests", "PerfectTapUITests", "PerfectTapStoreKitTests", "build", "DerivedData"}
# Pictographs, dingbats, misc symbols, ★ ✓ ⭐ ⏱ ♾; arrows (→ ⇒) are text, not decoration.
EMOJI = re.compile("[\U0001F300-\U0001FAFF☀-➿⭐★✓✔⌚-⏿♾]")
ESCAPE = re.compile(r"\\u\{([0-9A-Fa-f]{1,6})\}")
GATE = re.compile(r"\bArtImage\s*\(|\bArtText\.\w+\s*\(|\borLegacy\s*\(|AvatarView\.inlineText\s*\(")
MODEL_RENDER = re.compile(r"Text\(\s*(?:[\w.]+\.(?:icon|emoji)|avatarEmoji|guestEmoji|emoji|badgeEmoji)\s*\)")
ALLOWED_LINE = re.compile(r"\bprint\(|\bLogger\b|\bos_log\(|\blog\.\w+\(|ShareLink\(item:")
MODEL_DIRS = ("Models/",)
BLOCKED_FILES = {"Views/Game/ReviveModalView.swift": "O4 + gameplay gate (C-22)"}
# Fallback data declared in view files whose render site is gated (B3).
VIEW_FALLBACK_DATA = [
    ("Views/Progression/ChallengesView.swift", re.compile(r"^\s*Challenge\(id:"), "ArtImage(challenge.artID) + ArtText.withCoinGlyph"),
    ("Views/Profile/ProfileView.swift", re.compile(r"^\s*bestScoreCard\("), "ArtImage(mode art) in bestScoreCard"),
    ("Views/Tutorial/TutorialView.swift", re.compile(r'^\s*\("[^"]+",\s*"'), "ArtImage(tutorial art)"),
    ("Views/Progression/LuckyWheelView.swift", re.compile(r"🪙\", color, coins\)"), "ArtText.withCoinGlyph"),
    ("Views/Profile/ShopView.swift", re.compile(r'(?:actionButton\("BUY |return ")\\\(item\.price\) 🪙"'), "ArtText.withCoinGlyph"),
    ("Views/Social/FriendDetailView.swift", re.compile(r'return "👤"'), "avatarArtID nil -> avatar_default"),
]
LOOKBACK = 3


def decode_escape(m: re.Match) -> str:
    n = int(m.group(1), 16)
    return chr(n) if n <= 0x10FFFF else m.group(0)


def strip_line_comment(line: str) -> str:
    out, in_str, i = [], False, 0
    while i < len(line):
        c = line[i]
        if c == '"' and (i == 0 or line[i - 1] != "\\"):
            in_str = not in_str
        if not in_str and line.startswith("//", i):
            break
        out.append(c)
        i += 1
    return "".join(out)


def scan(root: str) -> dict[str, list[str]]:
    res: dict[str, list[str]] = {k: [] for k in ("ungated", "gated", "blocked", "data", "allowed")}
    base = os.path.join(root, APP)
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDE_DIRS and not d.endswith((".xcodeproj", ".xcassets")))
        for f in sorted(filenames):
            if not f.endswith(".swift"):
                continue
            full = os.path.join(dirpath, f)
            rel = os.path.relpath(full, base).replace(os.sep, "/")
            in_block_comment = False
            lines = open(full, encoding="utf-8").read().split("\n")
            code_lines: list[str] = []
            for raw in lines:
                line = raw
                if in_block_comment:
                    if "*/" in line:
                        line = line.split("*/", 1)[1]
                        in_block_comment = False
                    else:
                        code_lines.append("")
                        continue
                if "/*" in line and "*/" not in line.split("/*", 1)[1]:
                    line, in_block_comment = line.split("/*", 1)[0], True
                code_lines.append(strip_line_comment(line))
            for i, line in enumerate(code_lines):
                line = ESCAPE.sub(decode_escape, line)  # "\u{1FA99}" is an emoji too
                has_emoji = bool(EMOJI.search(line))
                model_render = bool(MODEL_RENDER.search(line))
                if not (has_emoji or model_render):
                    continue
                where = f"{rel}:{i + 1}: {line.strip()[:110]}"
                gated = False
                for j in range(i, max(-1, i - LOOKBACK - 1), -1):
                    if GATE.search(code_lines[j]):
                        gated = True
                        break
                    if j != i and re.search(r"\belse\b|^\s*\}\s*$", code_lines[j]):
                        break
                data_reason = next((why for path, rx, why in VIEW_FALLBACK_DATA if path == rel and rx.search(line)), None)
                if rel.startswith("Models/Art/") or rel.startswith("Components/Art/"):
                    continue  # mapping tables / the gate itself
                if rel.startswith(MODEL_DIRS):
                    if has_emoji:
                        res["data"].append(where)
                elif rel in BLOCKED_FILES:
                    res["blocked"].append(f"{where}  [{BLOCKED_FILES[rel]}]")
                elif ALLOWED_LINE.search(line):
                    res["allowed"].append(where)
                elif data_reason:
                    res["data"].append(f"{where}  [fallback data for {data_reason}]")
                elif gated:
                    res["gated"].append(where)
                else:
                    res["ungated"].append(where)
    return res


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))
    ap.add_argument("--strict", action="store_true", help="D10 mode: exit 1 if any ungated/gated/blocked row remains")
    ap.add_argument("--quiet", action="store_true", help="counts only")
    args = ap.parse_args()
    res = scan(args.root)
    titles = {
        "ungated": "UNGATED visible decorative emoji (no art gate yet)",
        "gated": "GATED fallback (open until the asset is approved, O3)",
        "blocked": "BLOCKED (owner gate, not editable in B3)",
        "data": "MODEL DATA (ids unchanged; fallback data only)",
        "allowed": "ALLOWED (share text, logs)",
    }
    for key in ("ungated", "gated", "blocked", "data", "allowed"):
        print(f"== {titles[key]}: {len(res[key])}")
        if not args.quiet:
            for row in res[key]:
                print(f"   {row}")
    open_rows = len(res["ungated"]) + len(res["gated"]) + len(res["blocked"])
    print(f"emoji scan: {open_rows} open visible row(s) "
          f"(ungated {len(res['ungated'])}, gated {len(res['gated'])}, blocked {len(res['blocked'])}); "
          f"D10 {'PASS' if open_rows == 0 else 'NOT MET (expected until O3/O4)'}"
          f"{'' if args.strict else ' [report-only]'}")
    return 1 if (args.strict and open_rows) else 0


if __name__ == "__main__":
    sys.exit(main())
