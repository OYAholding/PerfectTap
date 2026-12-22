#!/usr/bin/env python3
"""Source of the 46 group A vector candidates (A10 modes, A11 glyphs, A12 frames/badge).

Original PerfectTap geometry, written by hand as coordinates on a 64 x 64 grid.
No fonts, emoji sets, icon libraries or traced artwork are used. One style:
rounded strokes and solid fills in brand gold #FABA42 with orange #FF8A1F accents
on a transparent background; holes are cut with even-odd fills so every icon
works on #0A0A0F and on cards. Strokes are 4.5-5 units for 44 pt mode icons and
6 units for 20 pt glyphs (about 1.9 pt at display size).

These are CANDIDATES for the owner's review, not approved art. Regenerate:

    python3 design/art/source/build_vector_candidates.py   # writes design/art/vector/<id>.svg
"""
from __future__ import annotations

import math
import os

G = "#FABA42"   # brand gold
O = "#FF8A1F"   # brand orange
DIM = "#7A6232"  # muted gold for the locked frame
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "vector")


def f(v: float) -> str:
    s = f"{v:.2f}".rstrip("0").rstrip(".")
    return "0" if s == "-0" else s


def pt(cx, cy, r, deg):
    a = math.radians(deg)
    return cx + r * math.cos(a), cy + r * math.sin(a)


def stroke(color, w):
    return f'fill="none" stroke="{color}" stroke-width="{f(w)}" stroke-linecap="round" stroke-linejoin="round"'


def path(d, color, w=None, fill=False, evenodd=False):
    if fill:
        rule = ' fill-rule="evenodd"' if evenodd else ""
        extra = f' stroke="{color}" stroke-width="{f(w)}" stroke-linejoin="round"' if w else ""
        return f'<path d="{d}" fill="{color}"{rule}{extra}/>'
    return f'<path d="{d}" {stroke(color, w)}/>'


def line(x1, y1, x2, y2, color, w):
    return path(f"M{f(x1)} {f(y1)}L{f(x2)} {f(y2)}", color, w)


def circle(cx, cy, r, color, w=None):
    if w:
        return f'<circle cx="{f(cx)}" cy="{f(cy)}" r="{f(r)}" {stroke(color, w)}/>'
    return f'<circle cx="{f(cx)}" cy="{f(cy)}" r="{f(r)}" fill="{color}"/>'


def circ_d(cx, cy, r):
    """Circle as a subpath (for even-odd holes)."""
    return f"M{f(cx - r)} {f(cy)}a{f(r)} {f(r)} 0 1 0 {f(2 * r)} 0a{f(r)} {f(r)} 0 1 0 {f(-2 * r)} 0Z"


def poly_d(points):
    return "M" + "L".join(f"{f(x)} {f(y)}" for x, y in points) + "Z"


def star_pts(cx, cy, outer, inner, n=5, rot=-90.0):
    pts = []
    for i in range(2 * n):
        r = outer if i % 2 == 0 else inner
        pts.append(pt(cx, cy, r, rot + i * 180.0 / n))
    return pts


def arc_d(cx, cy, r, a0, a1):
    """Clockwise arc (screen coordinates) from angle a0 to a1 in degrees."""
    span = (a1 - a0) % 360
    x0, y0 = pt(cx, cy, r, a0)
    x1, y1 = pt(cx, cy, r, a1)
    return f"M{f(x0)} {f(y0)}A{f(r)} {f(r)} 0 {1 if span > 180 else 0} 1 {f(x1)} {f(y1)}"


def arrowhead(x, y, dx, dy, size, color, w):
    n = math.hypot(dx, dy)
    ux, uy = dx / n, dy / n
    pts = []
    for s in (1, -1):
        a = math.radians(150 * s)
        rx, ry = ux * math.cos(a) - uy * math.sin(a), ux * math.sin(a) + uy * math.cos(a)
        pts.append((x + rx * size, y + ry * size))
    return path(f"M{f(pts[0][0])} {f(pts[0][1])}L{f(x)} {f(y)}L{f(pts[1][0])} {f(pts[1][1])}", color, w)


def rounded_rect_rot(cx, cy, w, h, r, deg, color, sw):
    return (f'<rect x="{f(cx - w / 2)}" y="{f(cy - h / 2)}" width="{f(w)}" height="{f(h)}" rx="{f(r)}" '
            f'transform="rotate({f(deg)} {f(cx)} {f(cy)})" {stroke(color, sw)}/>')


# ------------------------------------------------------------------ shared parts
FLAME_OUTER = ("M32 6C40 18 50 24 50 38C50 50 42 58 32 58C22 58 14 50 14 38C14 30 18 24 22 20"
               "C22 28 26 31 28 31C26 22 28 12 32 6Z")
FLAME_INNER = "M32 30C36 36 42 40 42 47C42 53 37 57 32 57C27 57 22 53 22 47C22 42 27 37 32 30Z"
BOLT = poly_d([(38, 4), (14, 36), (30, 36), (24, 60), (50, 26), (34, 26), (42, 4)])
SKULL = ("M14 30A18 18 0 1 1 50 30L50 38Q50 42 46 43L44 43L44 50Q44 53 41 53L23 53Q20 53 20 50"
         "L20 43L18 43Q14 42 14 38Z")


def sword(tip, guard, end, blade, hilt, w):
    (tx, ty), (gx, gy), (ex, ey) = tip, guard, end
    dx, dy = gx - tx, gy - ty
    n = math.hypot(dx, dy)
    px, py = -dy / n * 6.5, dx / n * 6.5
    return "".join([
        line(tx, ty, gx, gy, blade, w),
        line(gx - px, gy - py, gx + px, gy + py, blade, w),
        line(gx, gy, ex, ey, hilt, w),
        circle(ex + dx / n * 3, ey + dy / n * 3, w * 0.75, hilt),
    ])


def crossed_swords(w, spark=False):
    body = sword((12, 12), (40, 40), (49, 49), G, O, w) + sword((52, 12), (24, 40), (15, 49), G, O, w)
    if spark:
        body += path(poly_d(star_pts(32, 16, 7, 2.6, n=4, rot=-90)), O, fill=True)
    return body


def skull_filled():
    holes = circ_d(24, 33, 5.5) + circ_d(40, 33, 5.5) + poly_d([(32, 38), (28.5, 44.5), (35.5, 44.5)])
    holes += poly_d([(26.5, 47), (28.5, 47), (28.5, 51), (26.5, 51)])
    holes += poly_d([(31, 47), (33, 47), (33, 51), (31, 51)])
    holes += poly_d([(35.5, 47), (37.5, 47), (37.5, 51), (35.5, 51)])
    return path(SKULL + holes, G, fill=True, evenodd=True)


def laurel(side):
    leaves = []
    angles = (110, 124, 138, 152, 166) if side < 0 else (70, 56, 42, 28, 14)
    for a in angles:
        x, y = pt(32, 32, 28.5, a)
        tilt = a + (90 if side > 0 else -90) + (25 * side)
        leaves.append(f'<ellipse cx="{f(x)}" cy="{f(y)}" rx="3.6" ry="1.7" '
                      f'transform="rotate({f(tilt)} {f(x)} {f(y)})" fill="{G}"/>')
    return "".join(leaves)


# --------------------------------------------------------------------- A10 modes
def spiral():
    pts = []
    for i in range(0, 118):
        t = math.radians(i * 10)
        r = 2.5 + 21.5 * i / 117
        pts.append(pt(32, 32, r, i * 10 - 90))
    return "M" + "L".join(f"{f(x)} {f(y)}" for x, y in pts)


def mode_endless():
    a1 = arc_d(32, 32, 20, 210, 20)
    a2 = arc_d(32, 32, 20, 30, 200)
    e1 = pt(32, 32, 20, 20)
    e2 = pt(32, 32, 20, 200)
    t1 = (-math.sin(math.radians(20)), math.cos(math.radians(20)))
    t2 = (-math.sin(math.radians(200)), math.cos(math.radians(200)))
    return (path(a1, G, 5) + arrowhead(*e1, *t1, 8, G, 5)
            + path(a2, O, 5) + arrowhead(*e2, *t2, 8, O, 5))


MODES = {
    "mode_classic": circle(32, 32, 24, G, 5) + circle(32, 32, 14, O, 5) + circle(32, 32, 5, G),
    "mode_endless": mode_endless(),
    "mode_timed": (circle(32, 36, 20, G, 5) + line(32, 16, 32, 10, G, 5) + line(26, 8, 38, 8, G, 5)
                   + line(*pt(32, 36, 21, 315), *pt(32, 36, 26.5, 315), G, 5)
                   + line(32, 36, *pt(32, 36, 12, 300), O, 5) + circle(32, 36, 3.2, O)),
    "mode_sudden_death": (path(SKULL, G, 4.5) + circle(24.5, 33, 5, O) + circle(39.5, 33, 5, O)
                          + path(poly_d([(32, 39), (29.5, 44), (34.5, 44)]), G, 2, fill=True)
                          + path("M33 12.5L29.5 18.5L34.5 21.5L31 27", G, 3.5)),
    "mode_combo_frenzy": (rounded_rect_rot(21, 43, 26, 14, 7, -45, G, 4.5)
                          + rounded_rect_rot(37, 27, 26, 14, 7, -45, O, 4.5)
                          + line(49, 6, 49, 12, G, 4) + line(55, 15, 60, 12, G, 4)
                          + line(52, 21, 58, 23, G, 4)),
    "mode_zen": (path("M14 50C14 28 28 14 50 14C50 36 36 50 14 50Z", G, 4.5)
                 + line(14, 50, 9, 55, G, 4.5) + line(18, 46, 40, 24, O, 4)
                 + line(27, 37, 27, 29, O, 3.5) + line(33, 31, 41, 31, O, 3.5)),
    "mode_duel": crossed_swords(5, spark=True),
    "mode_precision": (circle(32, 32, 18, G, 4.5) + line(32, 6, 32, 20, G, 4.5) + line(32, 44, 32, 58, G, 4.5)
                       + line(6, 32, 20, 32, G, 4.5) + line(44, 32, 58, 32, G, 4.5) + circle(32, 32, 4, O)),
    "mode_chaos": path(spiral(), G, 4.5) + circle(32, 32, 3, O),
    "mode_mirror": ("".join(line(32, a, 32, b, G, 3) for a, b in ((8, 12), (19, 23), (30, 34), (41, 45), (52, 56)))
                    + path(poly_d([(26, 16), (26, 48), (8, 48)]), G, 3, fill=True)
                    + path(poly_d([(38, 16), (38, 48), (56, 48)]), O, 4)),
    "mode_invisible_zone": (path("M6 32Q32 8 58 32Q32 56 6 32Z", G, 4.5) + circle(32, 32, 7, G)
                            + line(12, 52, 52, 12, O, 5)),
    "mode_rush": (path(poly_d([(40, 6), (20, 36), (32, 36), (27, 58), (50, 26), (37, 26), (44, 6)]), G, 2.5,
                       fill=True)
                  + line(5, 22, 17, 22, O, 4) + line(4, 32, 14, 32, O, 4) + line(8, 42, 18, 42, O, 4)),
    "mode_hardcore_combo": (path(arc_d(32, 33, 27, 120, 60), O, 4)
                            + f'<g transform="translate(32 36) scale(0.7) translate(-32 -32)">'
                            + path(FLAME_OUTER, G, fill=True) + path(FLAME_INNER, O, fill=True) + "</g>"),
    "mode_tiny_window": ('<rect x="8" y="26" width="48" height="14" rx="7" ' + stroke(G, 4) + "/>"
                         + '<rect x="29" y="21" width="6" height="24" rx="2" fill="' + O + '"/>'
                         + path(poly_d([(32, 16), (27, 8), (37, 8)]), G, 2, fill=True)
                         + path(poly_d([(32, 50), (27, 58), (37, 58)]), G, 2, fill=True)),
    "mode_focus": (path("M8 22V13Q8 8 13 8H22", G, 5) + path("M42 8H51Q56 8 56 13V22", G, 5)
                   + path("M56 42V51Q56 56 51 56H42", G, 5) + path("M22 56H13Q8 56 8 51V42", G, 5)
                   + circle(32, 32, 10, O, 4.5) + circle(32, 32, 3.5, O)),
    "mode_practice": ('<rect x="10" y="44" width="10" height="12" rx="2" fill="' + G + '"/>'
                      + '<rect x="27" y="36" width="10" height="20" rx="2" fill="' + G + '"/>'
                      + '<rect x="44" y="28" width="10" height="28" rx="2" fill="' + G + '"/>'
                      + path("M10 32L22 22L32 26L48 10", O, 4.5) + arrowhead(48, 10, 1, -1, 8, O, 4.5)),
}


# -------------------------------------------------------------------- A11 glyphs
W = 6


def gamepad():
    body = ("M18 20H46C54 20 58 28 58 36C58 46 54 52 48 52C43 52 41 46 37 44H27C23 46 21 52 16 52"
            "C10 52 6 46 6 36C6 28 10 20 18 20Z")
    plus = poly_d([(16.5, 28), (21.5, 28), (21.5, 32), (25.5, 32), (25.5, 37), (21.5, 37), (21.5, 41),
                   (16.5, 41), (16.5, 37), (12.5, 37), (12.5, 32), (16.5, 32)])
    return path(body + plus + circ_d(43, 31, 3.3) + circ_d(49.5, 37.5, 3.3), G, fill=True, evenodd=True)


def burst():
    radii = [29, 17, 25, 16, 28, 17, 24, 16, 29, 17, 26, 16, 27, 17, 24, 16]
    pts = [pt(32, 32, r, -90 + i * 22.5) for i, r in enumerate(radii)]
    inner = [pt(32, 32, r * 0.5, -90 + i * 22.5) for i, r in enumerate(radii)]
    return path(poly_d(pts), G, 2, fill=True) + path(poly_d(inner), O, fill=True)


def coin(cx, cy, r):
    return path(circ_d(cx, cy, r) + circ_d(cx, cy, r * 0.58), G, fill=True, evenodd=True) + circle(cx, cy, r * 0.58, O)


GLYPHS = {
    "glyph_timer": (circle(32, 36, 19, G, W) + line(32, 17, 32, 11, G, W) + line(25, 8, 39, 8, G, W)
                    + line(32, 36, 40, 28, O, W)),
    "glyph_skull_crossbones": (line(12, 42, 52, 58, G, W) + line(12, 58, 52, 42, G, W)
                               + "".join(circle(x, y, 4.2, G) for x, y in ((10, 40), (10, 60), (54, 40), (54, 60)))
                               + path("M18 24A14 14 0 1 1 46 24L46 30Q46 33 43 33L41 33L41 38L23 38L23 33L21 33"
                                      "Q18 33 18 30Z" + circ_d(26, 25, 4.2) + circ_d(38, 25, 4.2), G,
                                      fill=True, evenodd=True)),
    "glyph_infinity": path("M32 32C26 21 9 21 9 32C9 43 26 43 32 32C38 21 55 21 55 32C55 43 38 43 32 32Z", G, W),
    "glyph_swords": crossed_swords(W),
    "glyph_chain": ('<rect x="17" y="7" width="17" height="29" rx="8.5" ' + stroke(G, W) + "/>"
                    + '<rect x="30" y="28" width="17" height="29" rx="8.5" ' + stroke(O, W) + "/>"),
    "glyph_star": path(poly_d(star_pts(32, 34, 27, 11.5)), G, 4, fill=True),
    "glyph_star_glow": (path(poly_d(star_pts(32, 33, 19, 8)), G, 3, fill=True)
                        + "".join(line(*pt(32, 33, 23.5, a), *pt(32, 33, 28, a), O, 4.5)
                                  for a in (-54, 18, 90, 162, 234))),
    "glyph_military_medal": (path(poly_d([(21, 5), (43, 5), (43, 21), (32, 28), (21, 21)]), O, 2, fill=True)
                             + line(32, 7, 32, 22, G, 3)
                             + path(poly_d(star_pts(32, 44, 16, 7)), G, 3, fill=True)),
    "glyph_gamepad": gamepad(),
    "glyph_target": circle(32, 32, 24, G, W) + circle(32, 32, 12, O, W) + circle(32, 32, 4.5, G),
    "glyph_medal": (line(20, 6, 29, 28, O, W) + line(44, 6, 35, 28, O, W)
                    + path(circ_d(32, 42, 16) + circ_d(32, 42, 9.5), G, fill=True, evenodd=True)
                    + circle(32, 42, 5.5, O)),
    "glyph_fist": ("".join(f'<rect x="{x}" y="11" width="8.5" height="20" rx="4.25" fill="{G}"/>'
                           for x in (13, 22.5, 32, 41.5))
                   + '<rect x="13" y="25" width="37" height="26" rx="9" fill="' + G + '"/>'
                   + '<rect x="20" y="47" width="23" height="11" rx="3" fill="' + G + '"/>'
                   + '<rect x="9" y="29.5" width="27" height="9" rx="4.5" fill="' + O + '"/>'),
    "glyph_skull": skull_filled(),
    "glyph_burst": burst(),
    "glyph_sparkle": (path("M38 6Q41 24 58 27Q41 30 38 48Q35 30 18 27Q35 24 38 6Z", G, 1.5, fill=True)
                      + path("M16 38Q17.5 46 25 47.5Q17.5 49 16 57Q14.5 49 7 47.5Q14.5 46 16 38Z", O, 1.5, fill=True)
                      + circle(50, 52, 3.5, G)),
    "glyph_money_bag": (path("M24 18C12 28 8 40 10 48C12 56 20 58 32 58C44 58 52 56 54 48C56 40 52 28 40 18Z"
                             + "M24 17L19 7Q32 11 45 7L40 17Z", G, fill=True)
                        + line(22, 18, 42, 18, O, 5) + coin(32, 41, 9)),
    "glyph_link": (rounded_rect_rot(23, 41, 28, 15, 7.5, -45, G, W)
                   + rounded_rect_rot(41, 23, 28, 15, 7.5, -45, O, W)),
    "glyph_fire": path(FLAME_OUTER, G, fill=True) + path(FLAME_INNER, O, fill=True),
    "glyph_trident": (line(32, 26, 32, 53, G, W) + path("M16 16V22Q16 30 32 30Q48 30 48 22V16", G, W)
                      + line(32, 12, 32, 30, G, W)
                      + path(poly_d([(16, 5), (11, 15), (21, 15)]), G, 2, fill=True)
                      + path(poly_d([(48, 5), (43, 15), (53, 15)]), G, 2, fill=True)
                      + path(poly_d([(32, 2), (27, 12), (37, 12)]), G, 2, fill=True)
                      + circle(32, 57, 4.5, O)),
    "glyph_joystick": ('<rect x="11" y="44" width="42" height="13" rx="5" fill="' + G + '"/>'
                       + line(32, 44, 32, 24, G, W) + circle(32, 17, 9.5, O) + circle(45, 40, 3.5, O)),
    "glyph_coin_rain": (coin(18, 25, 9) + coin(45, 23, 9) + coin(30, 49, 9)
                        + "".join(line(x, y - 9, x, y - 4, G, 3) for x, y in ((14, 13), (22, 13), (41, 11), (49, 11),
                                                                           (26, 37), (34, 37)))),
    "glyph_eagle": (path(poly_d([(26, 24), (4, 15), (8, 23), (3, 26), (10, 32), (6, 35), (14, 39), (27, 37)])
                         + poly_d([(38, 24), (60, 15), (56, 23), (61, 26), (54, 32), (58, 35), (50, 39), (37, 37)]),
                         G, 1.5, fill=True)
                    + path(poly_d([(26, 22), (38, 22), (36, 44), (32, 49), (28, 44)]), G, 1.5, fill=True)
                    + circle(32, 15, 6.5, G)
                    + path(poly_d([(36, 13), (43, 16.5), (36, 19)]), O, 1.5, fill=True)
                    + path(poly_d([(28, 46), (23, 58), (32, 54), (41, 58), (36, 46)]), O, 1.5, fill=True)),
    "glyph_speed": (path("M6 24H38C46 24 48 14 42 12C38 10 34 14 36 18", G, W)
                    + path("M6 36H48C56 36 58 46 52 48C48 50 44 46 46 42", O, W)
                    + line(10, 48, 28, 48, G, W)),
    "glyph_hundred": (circle(32, 32, 23, G, W) + path("M21 33L29 41L44 25", O, W)
                      ),
    "glyph_shield": (path("M32 6L52 13V30C52 44 43 53 32 58C21 53 12 44 12 30V13Z", G, W)
                     + path("M22 27L32 36L42 27", O, W)),
    "glyph_bolt": path(BOLT, G, 2.5, fill=True),
    "glyph_trend": (path("M8 8V56H56", G, 5) + path("M16 44L28 32L36 38L52 20", O, W)
                    + arrowhead(52, 20, 16, -18, 9, O, W)),
}


# ---------------------------------------------------------------------- A12
FRAMES = {
    "ach_frame_unlocked": (circle(32, 32, 24, G, 4) + circle(32, 32, 19.5, O, 2) + laurel(-1) + laurel(1)
                           + path(poly_d(star_pts(32, 5.5, 5.5, 2.3)), G, fill=True)),
    "ach_frame_locked": (path(arc_d(32, 32, 24, 112, 68), DIM, 4) + circle(32, 32, 19.5, DIM, 2)
                         + path("M28.5 49V45.5A3.5 3.5 0 0 1 35.5 45.5V49", G, 2.6)
                         + '<rect x="25.5" y="48.5" width="13" height="10.5" rx="2.2" fill="' + G + '"/>'),
    "badge_h2h": (path(poly_d([(7, 14), (27, 32), (7, 50)]), G, 4, fill=True)
                  + path(poly_d([(57, 14), (37, 32), (57, 50)]), O, 4, fill=True)),
}


def document(body: str) -> str:
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">\n'
            f"{body}\n</svg>\n")


def build(out_dir: str = OUT) -> list[str]:
    os.makedirs(out_dir, exist_ok=True)
    written = []
    for table in (MODES, GLYPHS, FRAMES):
        for aid, body in table.items():
            p = os.path.join(out_dir, f"{aid}.svg")
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(document(body.replace("/><", "/>\n<")))
            written.append(aid)
    return written


if __name__ == "__main__":
    ids = build()
    print(f"wrote {len(ids)} SVG candidates to {os.path.normpath(OUT)}")
