#!/usr/bin/env python3
"""Counts for docs/ux/AUDIT_1.2.1.he.md (1.2.1 Wave 1 / A1). Read-only.

Scans the app target sources (ios/PerfectTap, excluding the three test targets)
and prints:
  * decorative emoji: lines that contain an emoji inside code that is not a
    comment and not a print/log call, per file, with file:line
  * text glyphs used as icons (checkmark / star characters)
  * hard-coded fonts, colours, a11y modifiers, alerts / sheets / dialogs
  * per-screen breakdown for the screen files listed in SCREENS

Usage:
  python3 scripts/design/ux_audit_counts.py            # summary + per-screen
  python3 scripts/design/ux_audit_counts.py --emoji    # every emoji line
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "ios" / "PerfectTap"
EXCLUDE_DIRS = {"PerfectTapTests", "PerfectTapUITests", "PerfectTapStoreKitTests", "build"}

# Emoji: Extended_Pictographic approximation (no regex module in stdlib).
EMOJI_RE = re.compile(
    "[\U0001F000-\U0001FAFF"   # pictographs, emoticons, transport, symbols ext.
    "☀-➿"             # misc symbols + dingbats (includes ✓ ★ ✅ ⚡)
    "⬀-⯿"             # arrows/stars (⭐ U+2B50)
    "⌀-⏿"             # misc technical (⏱ ⌛)
    "←-⇿"             # arrows
    "〰〽㊗㊙"
    "]")
# Text glyphs used as icons (count separately; plan §2 row "✓ ו-★ טקסטואליים").
GLYPH_CHARS = {"✓": "✓", "✔": "✔", "★": "★", "☆": "☆"}
# Typographic characters that live in the ranges above but are not emoji.
NOT_EMOJI = {"→", "←", "↑", "↓", "↔", "↩", "•", "…"}

LOG_RE = re.compile(r"\b(print|debugPrint|NSLog|os_log|logger\.|Logger\(|log\.)")

PATTERNS = {
    "Color(red:":                 re.compile(r"Color\(red:"),
    ".font(.system(size:":        re.compile(r"\.font\(\.system\(size:"),
    "Font.system(size:/UIFont.systemFont(ofSize:": re.compile(r"(?<!\.font\()\.system\(size:|systemFont\(ofSize:"),
    "font < 11pt (.system(size: 8|9|10)": re.compile(r"\.system\(size:\s*(?:[5-9]|10)(?:\.\d+)?\b"),
    "text white opacity <= 0.45 (fails AA on #0A0A0F)": re.compile(r"foreground(?:Color|Style)\(\s*(?:Color)?\.white\.opacity\(0?\.(?:[0-3]\d*|4|4[0-5]\d*)\)"),
    ".accessibilityLabel(":       re.compile(r"\.accessibilityLabel\("),
    ".accessibilityHidden(":      re.compile(r"\.accessibilityHidden\("),
    ".accessibilityHint(":        re.compile(r"\.accessibilityHint\("),
    "accessibility announcements (UIAccessibility.post / AccessibilityNotification)": re.compile(r"UIAccessibility\.post|AccessibilityNotification"),
    "accessibilityReduceMotion":  re.compile(r"accessibilityReduceMotion|isReduceMotionEnabled"),
    "dynamicTypeSize / @ScaledMetric": re.compile(r"dynamicTypeSize|@ScaledMetric"),
    ".alert(":                    re.compile(r"\.alert\("),
    ".sheet(":                    re.compile(r"\.sheet\("),
    ".fullScreenCover(":          re.compile(r"\.fullScreenCover\("),
    ".confirmationDialog(":       re.compile(r"\.confirmationDialog\("),
    "haptics in UI (UIImpact/UINotification/UISelection/sensoryFeedback)": re.compile(r"UIImpactFeedbackGenerator|UINotificationFeedbackGenerator|UISelectionFeedbackGenerator|sensoryFeedback"),
}

SCREENS = [
    ("Home", ["Views/Home/HomeView.swift", "Views/Home/BestScoresCard.swift"]),
    ("Mode select", ["Views/Modes/ModeSelectView.swift", "Models/GameMode.swift"]),
    ("Game HUD", ["Views/Game/GameView.swift", "Views/Game/TapBarView.swift"]),
    ("Revive", ["Views/Game/ReviveModalView.swift"]),
    ("Game Over", ["Views/GameOver/GameOverView.swift"]),
    ("Shop", ["Views/Profile/ShopView.swift", "Models/ShopItem.swift"]),
    ("Studio", ["Views/Profile/CosmeticStudio/CosmeticStudioShopSection.swift",
                "Views/Profile/CosmeticStudio/CosmeticPreviewStudioView.swift",
                "Views/Profile/CosmeticStudio/CosmeticStudioComponents.swift",
                "Views/Profile/CosmeticStudio/CosmeticPurchaseFlow.swift"]),
    ("Profile", ["Views/Profile/ProfileView.swift"]),
    ("Social/Friends", ["Views/Social/FriendsView.swift", "Views/Social/FriendDetailView.swift",
                        "Views/Social/SocialComponents.swift", "Views/Social/DuelLobbyView.swift",
                        "Views/Social/DuelResultsView.swift", "Views/Social/BlockedPlayersView.swift"]),
    ("Leaderboard", ["Views/Social/LeaderboardView.swift"]),
    ("Progression", ["Views/Progression/DailyQuestsView.swift", "Views/Progression/ChallengesView.swift",
                     "Views/Progression/SeasonPassView.swift", "Views/Progression/DailyRewardsView.swift",
                     "Views/Progression/LuckyWheelView.swift", "Views/Progression/AchievementsView.swift",
                     "Views/Progression/TimingProgressView.swift",
                     "Models/Achievement.swift", "Models/Quest.swift", "Models/SeasonPass.swift"]),
    ("Tutorial", ["Views/Tutorial/TutorialView.swift"]),
    ("Settings", ["Views/Settings/GameSettingsView.swift", "Views/Settings/LegalTextView.swift"]),
    ("Auth/Onboarding", ["Views/Auth/SetUsernameView.swift", "Views/Auth/LoginView.swift"]),
]


def app_files():
    for p in sorted(APP.rglob("*.swift")):
        rel = p.relative_to(APP)
        if rel.parts[0] in EXCLUDE_DIRS or rel.parts[0].endswith(".xcodeproj"):
            continue
        # 1.2.1 A2 token mirror (not wired into any view): keep the baseline comparable.
        if rel.parts[:2] == ("Utils", "DesignSystem"):
            continue
        yield rel, p.read_text(encoding="utf-8").splitlines()


def strip_comment(line):
    # Drop // comments that are outside string literals (good enough for this codebase).
    out, in_str, i = [], False, 0
    while i < len(line):
        ch = line[i]
        if ch == '"' and (i == 0 or line[i - 1] != "\\"):
            in_str = not in_str
        if not in_str and line.startswith("//", i):
            break
        out.append(ch)
        i += 1
    return "".join(out)


def emoji_in(code):
    return [c for c in EMOJI_RE.findall(code) if c not in NOT_EMOJI and c not in GLYPH_CHARS]


def scan():
    emoji_lines, glyph_lines, counts, per_file = [], [], {k: 0 for k in PATTERNS}, {}
    in_block = False
    for rel, lines in app_files():
        fc = {k: 0 for k in PATTERNS}
        fc["emoji_lines"] = 0
        fc["glyph_lines"] = 0
        for n, raw in enumerate(lines, 1):
            s = raw.strip()
            if in_block:
                if "*/" in s:
                    in_block = False
                continue
            if s.startswith("/*"):
                in_block = "*/" not in s
                continue
            if s.startswith("//"):
                continue
            code = strip_comment(raw)
            is_log = bool(LOG_RE.search(code))
            if not is_log:
                em = emoji_in(code)
                if em:
                    emoji_lines.append((str(rel), n, "".join(dict.fromkeys(em)), s))
                    fc["emoji_lines"] += 1
                gl = [c for c in code if c in GLYPH_CHARS]
                if gl:
                    glyph_lines.append((str(rel), n, "".join(dict.fromkeys(gl)), s))
                    fc["glyph_lines"] += 1
            for k, rx in PATTERNS.items():
                m = len(rx.findall(code))
                counts[k] += m
                fc[k] += m
        per_file[str(rel)] = fc
    return emoji_lines, glyph_lines, counts, per_file


def main():
    emoji_lines, glyph_lines, counts, per_file = scan()
    if "--emoji" in sys.argv:
        for f, n, e, s in emoji_lines:
            print(f"{f}:{n}\t{e}\t{s[:110]}")
        print("--- text glyphs ---")
        for f, n, e, s in glyph_lines:
            print(f"{f}:{n}\t{e}\t{s[:110]}")
        return
    print("== App-wide (ios/PerfectTap, test targets excluded) ==")
    print(f"emoji lines (non-comment, non-log): {len(emoji_lines)}")
    print(f"emoji files: {len({f for f, *_ in emoji_lines})}")
    print(f"text-glyph lines (✓ ✔ ★ ☆): {len(glyph_lines)}")
    for k, v in counts.items():
        print(f"{k}: {v}")
    print("\n== Per screen ==")
    keys = ["emoji_lines", "glyph_lines", "Color(red:", ".font(.system(size:", "font < 11pt (.system(size: 8|9|10)",
            "text white opacity <= 0.45 (fails AA on #0A0A0F)",
            ".accessibilityLabel(", "accessibilityReduceMotion", ".alert(", ".sheet(", ".fullScreenCover(", ".confirmationDialog("]
    short = ["emoji", "glyph", "Color(red:", "font(size:)", "<11pt", "lowOpacityText", "a11yLabel", "reduceMotion", "alert", "sheet", "fullScreen", "confDialog"]
    print("| screen | " + " | ".join(short) + " |")
    print("|---" * (len(short) + 1) + "|")
    for name, files in SCREENS:
        tot = [sum(per_file.get(f, {}).get(k, 0) for f in files) for k in keys]
        missing = [f for f in files if f not in per_file]
        print(f"| {name} | " + " | ".join(str(t) for t in tot) + " |" + (f" MISSING {missing}" if missing else ""))
    print("\n== Emoji lines per file ==")
    by = {}
    for f, *_ in emoji_lines:
        by[f] = by.get(f, 0) + 1
    for f, c in sorted(by.items(), key=lambda x: -x[1]):
        print(f"{c:4d}  {f}")


if __name__ == "__main__":
    main()
