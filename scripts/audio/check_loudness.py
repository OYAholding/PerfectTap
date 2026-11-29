#!/usr/bin/env python3
"""Loudness / peak / duration check for the cosmetic sound packs.

    python3 scripts/audio/check_loudness.py            # check + write the report
    python3 scripts/audio/check_loudness.py --no-write # check only

Reads every CAF listed in ios/PerfectTap/Resources/Sounds/audio_manifest.json
(16-bit LPCM CAF parsed directly, stdlib only) and compares it with the Classic
pack, whose sounds are the built-in tones (re-synthesised exactly as
SoundEngine does, via generate_sound_packs.default_tone).

Metrics per file
  * sample peak (dBFS) and clipped samples (|s| >= 32767)
  * true-peak estimate (dBTP): 4x Catmull-Rom oversampling of the samples
  * RMS (dBFS)
  * LUFS-approx: ITU-R BS.1770 K-weighting (shelf + RLB high-pass), momentary
    loudness (400 ms window, 10 ms hop), maximum over the file; a sound shorter
    than 400 ms is measured in a zero-padded 400 ms window, so this is a
    "loudness of the hit" figure, not integrated programme loudness.
  * duration

Checks (exit 1 on any FAIL)
  * no clipped samples; sample peak <= event ceiling (-9 dBFS tap/good/great,
    -3 dBFS others); true-peak estimate <= -1 dBTP
  * duration <= the per-event maximum (same limits as the generator and the
    unit test CosmeticAudioTests.testFileDurationsWithinLimits)
  * per event, spread across the three themed packs <= 4 LU (warn > 2.5 LU)
  * per event, |pack - Classic| <= 4 LU (warn > 2.5 LU). lifeLost and gameOver
    compare with Classic comboBreak (Classic has no such sounds; the generator
    uses the same reference).

Report: design/cosmetics/audio_loudness_report.md (+ .json).
"""

import importlib.util
import json
import math
import os
import struct
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SOUNDS = os.path.join(ROOT, "ios", "PerfectTap", "Resources", "Sounds")
REPORT = os.path.join(ROOT, "design", "cosmetics", "audio_loudness_report")
SR = 44100

MAX_MS = {"tap": 220, "good": 220, "great": 220, "perfect": 400, "miss": 300, "lifeLost": 500, "gameOver": 900}
CEILING_DB = {"tap": -9.0, "good": -9.0, "great": -9.0,
              "perfect": -3.0, "miss": -3.0, "lifeLost": -3.0, "gameOver": -3.0}
CLASSIC_REF = {"tap": "good", "good": "good", "great": "great", "perfect": "perfect", "miss": "miss",
               "lifeLost": "comboBreak", "gameOver": "comboBreak"}
TRUE_PEAK_MAX = -1.0
SPREAD_FAIL, SPREAD_WARN = 4.0, 2.5
CLASSIC_FAIL, CLASSIC_WARN = 4.0, 2.5
PACKS = ["quack_attack", "purrfect_tap", "boom_mode"]
EVENTS = ["good", "great", "perfect", "miss", "lifeLost", "gameOver", "tap"]


def read_caf(path):
    """16-bit little-endian mono LPCM CAF -> list of floats in [-1, 1)."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"caff":
        raise ValueError("not a CAF: %s" % path)
    i = 8
    fmt = None
    while i + 12 <= len(data):
        ctype = data[i:i + 4]
        size = struct.unpack(">q", data[i + 4:i + 12])[0]
        body = i + 12
        if ctype == b"desc":
            rate, fid, flags, bpp, fpp, ch, bits = struct.unpack(">d4sIIIII", data[body:body + 32])
            fmt = (rate, fid, flags, ch, bits)
        elif ctype == b"data":
            if fmt is None or fmt[1] != b"lpcm" or fmt[3] != 1 or fmt[4] != 16 or int(fmt[0]) != SR:
                raise ValueError("unexpected CAF format %r in %s" % (fmt, path))
            little = bool(fmt[2] & 2)
            end = len(data) if size < 0 else body + size
            raw = data[body + 4:end]                      # skip edit count
            n = len(raw) // 2
            vals = struct.unpack(("<" if little else ">") + "%dh" % n, raw[:n * 2])
            return [v / 32768.0 for v in vals], list(vals)
        i = body + size
    raise ValueError("no data chunk in %s" % path)


class Biquad:
    def __init__(self, b, a):
        self.b0, self.b1, self.b2 = b
        self.a1, self.a2 = a
        self.z1 = self.z2 = 0.0

    def tick(self, x):
        y = self.b0 * x + self.z1
        self.z1 = self.b1 * x - self.a1 * y + self.z2
        self.z2 = self.b2 * x - self.a2 * y
        return y


def k_weighting():
    """BS.1770 stage 1 (high shelf, +4 dB) and stage 2 (RLB high-pass), designed
    for 44.1 kHz from the published analogue parameters."""
    fc, g, q = 1681.974450955533, 3.999843853973347, 0.7071752369554196
    k = math.tan(math.pi * fc / SR); vh = 10 ** (g / 20); vb = vh ** 0.4996667741545416
    a0 = 1 + k / q + k * k
    shelf = Biquad(((vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0),
                   (2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0))
    fc, q = 38.13547087602444, 0.5003270373238773
    k = math.tan(math.pi * fc / SR); a0 = 1 + k / q + k * k
    hp = Biquad((1.0, -2.0, 1.0), (2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0))
    return shelf, hp


def lufs_momentary_max(x):
    shelf, hp = k_weighting()
    y = [hp.tick(shelf.tick(s)) for s in x]
    win, hop = int(0.4 * SR), int(0.01 * SR)
    if len(y) < win:
        y = y + [0.0] * (win - len(y))
    sq = [v * v for v in y]
    acc = sum(sq[:win]); best = acc
    for start in range(hop, len(sq) - win + 1, hop):
        acc = sum(sq[start:start + win])
        best = max(best, acc)
    ms = best / win
    return -0.691 + 10 * math.log10(max(ms, 1e-12))


def true_peak(x):
    """4x Catmull-Rom oversampling: catches most inter-sample overs."""
    pk = max(abs(v) for v in x)
    for i in range(1, len(x) - 2):
        p0, p1, p2, p3 = x[i - 1], x[i], x[i + 1], x[i + 2]
        for t in (0.25, 0.5, 0.75):
            v = 0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t * t
                       + (-p0 + 3 * p1 - 3 * p2 + p3) * t * t * t)
            if abs(v) > pk:
                pk = abs(v)
    return pk


def db(v):
    return 20 * math.log10(max(v, 1e-9))


def measure(x, ints=None):
    n = len(x)
    pk = max(abs(v) for v in x)
    return {
        "durationMs": round(n * 1000.0 / SR, 1),
        "peakDbfs": round(db(pk), 2),
        "truePeakDbtp": round(db(true_peak(x)), 2),
        "rmsDbfs": round(db(math.sqrt(sum(v * v for v in x) / n)), 2),
        "lufsM": round(lufs_momentary_max(x), 2),
        "clipped": sum(1 for v in ints if abs(v) >= 32767) if ints is not None else 0,
    }


def classic_tones():
    spec = importlib.util.spec_from_file_location(
        "pt_gen", os.path.join(ROOT, "scripts", "audio", "generate_sound_packs.py"))
    gen = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gen)
    return {k: measure(gen.default_tone(k)) for k in gen.DEFAULT_TONES}


def main():
    write = "--no-write" not in sys.argv
    with open(os.path.join(SOUNDS, "audio_manifest.json")) as f:
        manifest = json.load(f)
    classic = classic_tones()
    rows, fails, warns = [], [], []
    for s in manifest["sounds"]:
        x, ints = read_caf(os.path.join(ROOT, "ios", "PerfectTap", s["file"]))
        m = measure(x, ints)
        m.update({"id": s["id"], "pack": s["pack"], "event": s["event"]})
        ev = s["event"]
        if m["clipped"]:
            fails.append("%s: %d clipped samples" % (s["id"], m["clipped"]))
        if m["peakDbfs"] > CEILING_DB[ev] + 0.05:
            fails.append("%s: peak %.2f dBFS above the %s ceiling %.0f dBFS" % (s["id"], m["peakDbfs"], ev, CEILING_DB[ev]))
        if m["truePeakDbtp"] > TRUE_PEAK_MAX:
            fails.append("%s: true-peak estimate %.2f dBTP > %.0f dBTP" % (s["id"], m["truePeakDbtp"], TRUE_PEAK_MAX))
        if m["durationMs"] > MAX_MS[ev]:
            fails.append("%s: %.0f ms > %d ms max for %s" % (s["id"], m["durationMs"], MAX_MS[ev], ev))
        ref = classic[CLASSIC_REF[ev]]["lufsM"]
        m["classicRef"] = CLASSIC_REF[ev]
        m["deltaVsClassic"] = round(m["lufsM"] - ref, 2)
        d = abs(m["deltaVsClassic"])
        if d > CLASSIC_FAIL:
            fails.append("%s: %.1f LU vs Classic %s (> %.0f)" % (s["id"], m["deltaVsClassic"], CLASSIC_REF[ev], CLASSIC_FAIL))
        elif d > CLASSIC_WARN:
            warns.append("%s: %.1f LU vs Classic %s" % (s["id"], m["deltaVsClassic"], CLASSIC_REF[ev]))
        rows.append(m)

    spreads = {}
    for ev in EVENTS:
        per_pack = {}
        for p in PACKS:
            vals = [r["lufsM"] for r in rows if r["pack"] == p and r["event"] == ev]
            if vals:
                per_pack[p] = sum(vals) / len(vals)
        if len(per_pack) > 1:
            spread = max(per_pack.values()) - min(per_pack.values())
            spreads[ev] = {"perPack": {k: round(v, 2) for k, v in per_pack.items()}, "spreadLu": round(spread, 2)}
            if spread > SPREAD_FAIL:
                fails.append("%s: %.1f LU spread across packs (> %.0f)" % (ev, spread, SPREAD_FAIL))
            elif spread > SPREAD_WARN:
                warns.append("%s: %.1f LU spread across packs" % (ev, spread))

    # ---- report
    lines = ["# Cosmetic audio loudness / peak report", "",
             "Generated by `python3 scripts/audio/check_loudness.py` from the committed CAFs "
             "(generator v%s, master seed %s). LUFS-M = max momentary loudness, BS.1770 K-weighting, "
             "400 ms window (short sounds zero-padded): an approximation for short one-shots, not integrated "
             "programme loudness." % (manifest.get("generatorVersion"), manifest.get("masterSeed")), "",
             "**Result: %s** (%d files, %d failures, %d warnings)" % ("PASS" if not fails else "FAIL", len(rows), len(fails), len(warns)), "",
             "## Classic pack (built-in tones, reference)", "",
             "| Tone | Duration | Peak dBFS | RMS dBFS | LUFS-M |", "|---|---|---|---|---|"]
    for k, m in classic.items():
        lines.append("| `%s` | %.0f ms | %.2f | %.2f | %.2f |" % (k, m["durationMs"], m["peakDbfs"], m["rmsDbfs"], m["lufsM"]))
    lines += ["", "## Themed packs", "",
              "| Sound | Duration (max) | Peak dBFS (ceiling) | True peak dBTP | RMS dBFS | LUFS-M | Δ vs Classic |",
              "|---|---|---|---|---|---|---|"]
    for p in PACKS:
        for ev in EVENTS:
            for r in sorted((r for r in rows if r["pack"] == p and r["event"] == ev), key=lambda r: r["id"]):
                lines.append("| `%s` | %.0f ms (%d) | %.2f (%.0f) | %.2f | %.2f | %.2f | %+.1f LU vs `%s` |" % (
                    r["id"], r["durationMs"], MAX_MS[ev], r["peakDbfs"], CEILING_DB[ev], r["truePeakDbtp"],
                    r["rmsDbfs"], r["lufsM"], r["deltaVsClassic"], r["classicRef"]))
    lines += ["", "## Consistency across packs (mean LUFS-M per event)", "",
              "| Event | Quack Attack | Purrfect Tap | Boom Mode | Spread |", "|---|---|---|---|---|"]
    for ev, sp in spreads.items():
        pp = sp["perPack"]
        lines.append("| %s | %s | %s | %s | %.1f LU |" % (ev, pp.get("quack_attack", "—"), pp.get("purrfect_tap", "—"),
                                                        pp.get("boom_mode", "—"), sp["spreadLu"]))
    lines += ["", "Limits: no clipped samples; peak ≤ event ceiling; true peak ≤ %.0f dBTP; duration ≤ event max; "
              "spread ≤ %.0f LU (warn > %.1f); |Δ vs Classic| ≤ %.0f LU (warn > %.1f)."
              % (TRUE_PEAK_MAX, SPREAD_FAIL, SPREAD_WARN, CLASSIC_FAIL, CLASSIC_WARN)]
    if fails:
        lines += ["", "## Failures", ""] + ["- " + f for f in fails]
    if warns:
        lines += ["", "## Warnings", ""] + ["- " + w for w in warns]
    text = "\n".join(lines) + "\n"
    if write:
        with open(REPORT + ".md", "w") as f:
            f.write(text)
        with open(REPORT + ".json", "w") as f:
            json.dump({"pass": not fails, "failures": fails, "warnings": warns, "classic": classic,
                       "sounds": rows, "spreads": spreads}, f, indent=2)
            f.write("\n")
    print(text)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
