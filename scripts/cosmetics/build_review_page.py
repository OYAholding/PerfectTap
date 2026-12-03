#!/usr/bin/env python3
"""Builds the offline owner review page for the Cosmetic Studio art and audio.

    python3 scripts/cosmetics/build_review_page.py            # WAVs + index.html
    python3 scripts/cosmetics/build_review_page.py --no-wav   # index.html only
    python3 scripts/cosmetics/build_review_page.py --check    # validate only (no writes)

Output: design/cosmetics/review/index.html and design/cosmetics/review/audio/*.wav.

Per graphic the page shows, side by side on dark and checkerboard tiles:
  * the current catalog asset (Assets.xcassets, readiness from the manifest),
  * the original SVG fallback (design/cosmetics/fallback-svg + its @3x export in
    design/cosmetics/fallback-exports, recorded under `fallback` in the manifest),
  * the final master when one has been delivered (design/cosmetics/masters/<id>.png).
Every graphic and sound has a decision + note field saved in the browser's
localStorage, and an "Export notes" button downloads them as JSON. The page is
fully offline (no CDN, no network).

* Python stdlib only. Inputs: design/cosmetics/asset_manifest.json (art) and
  ios/PerfectTap/Resources/Sounds/audio_manifest.json (audio).
* Browsers cannot play CAF reliably, so every CAF is also converted to a
  browser-playable 16-bit PCM WAV with macOS `afconvert -f WAVE -d LEI16`
  (same samples, different container). The WAVs are committed (≈0.9 MB total)
  so the page works from a plain checkout; re-run this script after any sound
  changes.
* Every file the page references is checked to exist, and the HTML is parsed
  back with html.parser (balanced tags) — `--check` does only that.
"""

import html
import json
import os
import shutil
import struct
import subprocess
import sys
from html.parser import HTMLParser

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OUT_DIR = os.path.join(ROOT, "design", "cosmetics", "review")
WAV_DIR = os.path.join(OUT_DIR, "audio")
ART_MANIFEST = os.path.join(ROOT, "design", "cosmetics", "asset_manifest.json")
AUDIO_MANIFEST = os.path.join(ROOT, "ios", "PerfectTap", "Resources", "Sounds", "audio_manifest.json")
IOS_DIR = os.path.join(ROOT, "ios", "PerfectTap")
MASTERS_DIR = os.path.join(ROOT, "design", "cosmetics", "masters")
FALLBACK_SVG_DIR = os.path.join(ROOT, "design", "cosmetics", "fallback-svg")
LOUDNESS_REPORT = os.path.join(ROOT, "design", "cosmetics", "audio_loudness_report.json")

COLLECTION_NAMES = {"quack_attack": "Quack Attack", "purrfect_tap": "Purrfect Tap", "boom_mode": "Boom Mode"}
PACK_ORDER = ["quack_attack", "purrfect_tap", "boom_mode"]
EVENT_ORDER = ["good", "great", "perfect", "miss", "lifeLost", "gameOver", "tap"]

# Where each graphic shows up (docs/cosmetics/ART_REPLACEMENT_SPEC.md has the point sizes).
ART_USAGE = {
    ("lifeIcon", "imageName"):
        "Lives HUD (lives modes): one icon per remaining life, 22 pt (≤19 pt with 5 lives in Rush). "
        "Also Studio collection/item cards and Preview Studio.",
    ("lifeIcon", "secondaryImageName"):
        "Lives HUD: a lost life slot, shown right after a miss that costs a life.",
    ("tapButton", "emblemImageName"):
        "Tap button, every tap of every round: drawn left of the TAP! label at 1.05 × button height "
        "(84 pt on the 80 pt button), lifted 8 pt. Also Studio cards (56 pt button) and Preview Studio.",
    ("lifeLostEffect", "imageName"):
        "Life Lost effect: 4–6 feather sprites (≈40–50 pt) burst from the lives HUD on a miss that costs a life.",
    ("gameOverEffect", "imageName"):
        "Game Over effect: one sprite (≈1.5 × effect radius, up to ≈135–165 pt wide) on the Game Over "
        "screen once per round (not on quit, not with Visual Effects off).",
}

# Gameplay trigger per sound event (docs/cosmetics/AUDIO_POLICY.md §1).
AUDIO_TRIGGER = {
    "good": "GOOD tap (round-robin v1 → v2 → v3). Preview Studio: the tap button and “Good”.",
    "great": "GREAT tap, incl. a GREAT that reaches a combo milestone (round-robin v1 → v3). Preview: “Great”.",
    "perfect": "PERFECT tap, incl. a PERFECT that reaches a combo milestone. Preview: “Perfect”.",
    "miss": "MISS that does not cost a life, and a broken combo (incl. a Hardcore break on a GOOD). Preview: “Miss”.",
    "lifeLost": "MISS that costs a life (lives modes); replaces the miss sound. Preview: “Lose a life”.",
    "gameOver": "Round end, as the Game Over screen appears (the final tap's own sound is skipped). Preview: “Game Over”.",
    "tap": "UNUSED — gameplay never plays it and the Preview Studio no longer does either (QA-08). "
           "Candidate for removal, or for a future deliberate tap layer (owner decision).",
}

AUDIO_DESCRIPTION = {
    ("quack_attack", "tap"): "short quack",
    ("quack_attack", "good"): "soft quack, ±3 % pitch / formant per variant",
    ("quack_attack", "great"): "rising, playful quack",
    ("quack_attack", "perfect"): "double rising quack + sparkle pings",
    ("quack_attack", "miss"): "subdued low quack",
    ("quack_attack", "lifeLost"): "water splash",
    ("quack_attack", "gameOver"): "descending “wah-wah” quacks",
    ("purrfect_tap", "tap"): "soft boop",
    ("purrfect_tap", "good"): "soft pop, ±3 % per variant",
    ("purrfect_tap", "great"): "short purr",
    ("purrfect_tap", "perfect"): "chime + synthesized meow",
    ("purrfect_tap", "miss"): "short subdued meow",
    ("purrfect_tap", "lifeLost"): "soft puff",
    ("purrfect_tap", "gameOver"): "fading purr into a sad meow",
    ("boom_mode", "tap"): "mechanical click + short pop",
    ("boom_mode", "good"): "tick, ±3 % per variant",
    ("boom_mode", "great"): "spark crackle",
    ("boom_mode", "perfect"): "compact impact",
    ("boom_mode", "miss"): "fizzle",
    ("boom_mode", "lifeLost"): "cartoon explosion",
    ("boom_mode", "gameOver"): "final boom with rumble tail",
}

STATUS_LABEL = {
    "provisional-needs-sound-designer": "synthesized · needs sound designer",
    "provisional-pending-owner-listen": "synthesized · owner listen",
}

# Badge class per readiness / status word.
BADGE = {"final": "final", "fallback": "fallback", "provisional": "provisional", "synthesized": "synth",
         "not delivered": "missing", "unused": "unused"}

ART_DECISIONS = ["", "keep current (provisional)", "use SVG fallback", "wait for final master", "approve final master",
                 "replace / redo"]
SOUND_DECISIONS = ["", "approve", "needs sound designer", "drop"]


def rel(path):
    """Path relative to the page (design/cosmetics/review/)."""
    return os.path.relpath(path, OUT_DIR).replace(os.sep, "/")


def png_size(path):
    with open(path, "rb") as f:
        head = f.read(24)
    if head[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG: %s" % path)
    return struct.unpack(">II", head[16:24])


def kb(n):
    return "%.1f KB" % (n / 1024.0)


def load():
    with open(ART_MANIFEST) as f:
        art = json.load(f)
    with open(AUDIO_MANIFEST) as f:
        audio = json.load(f)
    return art, audio


def caf_path(sound):
    return os.path.join(IOS_DIR, sound["file"])


def wav_path(sound):
    return os.path.join(WAV_DIR, sound["id"] + ".wav")


def convert_wavs(audio):
    if not shutil.which("afconvert"):
        sys.exit("afconvert not found (macOS only). Run with --no-wav to rebuild the HTML only.")
    os.makedirs(WAV_DIR, exist_ok=True)
    wanted = set()
    for s in audio["sounds"]:
        out = wav_path(s)
        wanted.add(os.path.basename(out))
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16", caf_path(s), out], check=True)
    for name in os.listdir(WAV_DIR):   # drop WAVs of sounds that no longer exist
        if name.endswith(".wav") and name not in wanted:
            os.remove(os.path.join(WAV_DIR, name))


# ---------------------------------------------------------------- HTML

CSS = """
:root{--bg:#0d0d14;--panel:#171722;--line:#2a2a3a;--text:#ececf4;--muted:#9a9ab0;--gold:#f9bb42;--warn:#ff9f43;--ok:#38d17d}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
main{max-width:1200px;margin:0 auto;padding:24px 16px 64px}h1{font-size:26px;margin:0 0 4px}h2{margin:40px 0 8px;font-size:21px}
h3{margin:24px 0 8px;font-size:17px}p,li{color:var(--muted)}strong{color:var(--text)}code{font:13px ui-monospace,Menlo,monospace;color:var(--text)}
.banner{border:1px solid var(--warn);background:#2a1d0e;border-radius:12px;padding:12px 16px;margin:16px 0;color:#ffd9b0}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,540px),1fr));gap:16px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:14px;padding:14px}
.card h3{margin:0 0 6px;font-size:16px}.tiles{display:flex;gap:8px;flex-wrap:wrap;margin:8px 0}
.tile{border-radius:10px;padding:8px;display:flex;flex-direction:column;align-items:center;gap:4px;font-size:11px;color:var(--muted)}
.tile.dark{background:#0a0a0f;border:1px solid var(--line)}
.tile.light{background-color:#fff;background-image:linear-gradient(45deg,#ddd 25%,transparent 25%),linear-gradient(-45deg,#ddd 25%,transparent 25%),linear-gradient(45deg,transparent 75%,#ddd 75%),linear-gradient(-45deg,transparent 75%,#ddd 75%);background-size:16px 16px;background-position:0 0,0 8px,8px -8px,-8px 0;color:#444}
.tile img{image-rendering:auto;display:block}
dl{display:grid;grid-template-columns:max-content 1fr;gap:2px 10px;margin:6px 0 0;font-size:13px}dt{color:var(--muted)}dd{margin:0}
.pill{display:inline-block;border-radius:999px;padding:1px 8px;font-size:12px;font-weight:600;background:#3a2a10;color:var(--gold)}
.pill.unused{background:#3a1616;color:#ff8a8a}
table{width:100%;border-collapse:collapse;font-size:13px;margin:8px 0}th,td{border-bottom:1px solid var(--line);padding:8px 6px;text-align:left;vertical-align:top}
th{color:var(--muted);font-weight:600}td audio{width:220px;max-width:100%;height:32px}
.tablewrap{overflow-x:auto}.check{display:flex;gap:8px;align-items:flex-start;margin:4px 0;color:var(--muted)}
footer{margin-top:48px;color:var(--muted);font-size:12px}
.pill.final{background:#0f3321;color:var(--ok)}.pill.fallback{background:#13284a;color:#8cc4ff}
.pill.synth{background:#2a1f3d;color:#cdb4ff}.pill.missing{background:#26262f;color:var(--muted)}
.cmp{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px;margin:8px 0}
.col{background:#11111a;border:1px solid var(--line);border-radius:10px;padding:8px;min-width:0}
.col h4{margin:0 0 6px;font-size:13px;display:flex;gap:6px;align-items:center;flex-wrap:wrap}
.col .tiles{margin:0}.col .tile img{width:88px;height:88px}.col .empty{color:var(--muted);font-size:12px;padding:30px 4px;text-align:center;overflow-wrap:anywhere}
.col small{color:var(--muted);font-size:11px;display:block;overflow-wrap:anywhere}
.notes{display:flex;gap:8px;flex-wrap:wrap;align-items:flex-start;margin-top:8px}
.notes select,.notes textarea{background:#0b0b12;color:var(--text);border:1px solid var(--line);border-radius:8px;font:13px -apple-system,sans-serif;padding:6px}
.notes textarea{flex:1 1 220px;min-height:34px;resize:vertical}
td .notes{margin-top:0}td .notes textarea{min-width:160px}
.toolbar{position:sticky;top:0;z-index:2;background:var(--bg);padding:10px 0;border-bottom:1px solid var(--line);display:flex;gap:10px;align-items:center;flex-wrap:wrap}
.toolbar button{background:var(--gold);color:#1a1205;border:0;border-radius:8px;padding:8px 14px;font-weight:700;cursor:pointer}
.toolbar span{color:var(--muted);font-size:13px}
@media (max-width:700px){.cmp{grid-template-columns:1fr}.grid{grid-template-columns:1fr}}
"""

JS = """
(function(){
  var KEY='perfecttap-cosmetic-review-notes-v1', store={};
  try{store=JSON.parse(localStorage.getItem(KEY)||'{}')||{};}catch(e){store={};}
  function save(){try{localStorage.setItem(KEY,JSON.stringify(store));}catch(e){}
    var n=Object.keys(store).filter(function(k){return store[k].decision||store[k].note;}).length;
    var el=document.getElementById('note-count'); if(el){el.textContent=n+' item(s) with notes (saved in this browser only)';}}
  document.querySelectorAll('[data-item]').forEach(function(box){
    var id=box.getAttribute('data-item'), sel=box.querySelector('select'), ta=box.querySelector('textarea');
    var v=store[id]||{}; if(v.decision){sel.value=v.decision;} if(v.note){ta.value=v.note;}
    function upd(){store[id]={kind:box.getAttribute('data-kind'),decision:sel.value,note:ta.value,updated:new Date().toISOString()};save();}
    sel.addEventListener('change',upd); ta.addEventListener('input',upd);
  });
  save();
  document.getElementById('export-notes').addEventListener('click',function(){
    var out={page:'PerfectTap Cosmetic Studio review',exported:new Date().toISOString(),
             note:'Reviewer notes only. Nothing here is an owner approval until the owner signs off in the release ledger.',items:store};
    var blob=new Blob([JSON.stringify(out,null,2)],{type:'application/json'});
    var a=document.createElement('a'); a.href=URL.createObjectURL(blob);
    a.download='perfecttap-review-notes-'+new Date().toISOString().slice(0,10)+'.json';
    document.body.appendChild(a); a.click(); setTimeout(function(){URL.revokeObjectURL(a.href); a.remove();},0);
  });
  document.getElementById('clear-notes').addEventListener('click',function(){
    if(!confirm('Clear all notes saved in this browser?')){return;}
    store={}; try{localStorage.removeItem(KEY);}catch(e){} location.reload();
  });
})();
"""


def notes_box(item_id, kind, decisions):
    opts = "".join('<option value="%s">%s</option>' % (html.escape(d), html.escape(d or "— decision —"))
                   for d in decisions)
    return ('<div class="notes" data-item="%s" data-kind="%s"><select aria-label="Decision for %s">%s</select>'
            '<textarea placeholder="Note" aria-label="Note for %s"></textarea></div>'
            % (html.escape(item_id), kind, html.escape(item_id), opts, html.escape(item_id)))


def badge(word):
    return '<span class="pill %s">%s</span>' % (BADGE.get(word.split(" ")[0], ""), html.escape(word))


def tiles_for(path, label):
    w, h = png_size(path)
    src = html.escape(rel(path))
    return "".join('<div class="tile %s"><img src="%s" alt="%s on %s"><span>%s</span></div>'
                   % (bg, src, html.escape(label), bg, "%d×%d px" % (w, h) if bg == "dark" else "alpha check")
                   for bg in ("dark", "light"))


def master_path(asset_id):
    p = os.path.join(MASTERS_DIR, asset_id + ".png")
    return p if os.path.isfile(p) else None


def art_card(asset):
    aid = asset["id"]
    usage = ART_USAGE.get((asset["slot"], asset["catalogField"]), "")
    readiness = asset["readiness"]
    # 1. current catalog asset (@3x)
    out3 = [o for o in asset["outputs"] if o["scale"] == "3x"][0]
    cur = os.path.join(ROOT, out3["file"])
    sizes = ", ".join("@%s %s px (%s)" % (o["scale"], o["pixels"], kb(o["bytes"])) for o in asset["outputs"])
    origin = ("cut from the concept sheet (soft at @3x)" if readiness == "provisional"
              else "exported from %s" % asset.get("source", {}).get("file", "a master"))
    col_cur = ('<div class="col"><h4>Current catalog %s</h4><div class="tiles">%s</div>'
               '<small>%s · %s</small></div>' % (badge(readiness), tiles_for(cur, aid + " current"),
                                                  html.escape(sizes), html.escape(origin)))
    # 2. SVG fallback
    fb = asset.get("fallback")
    if fb:
        f3 = [o for o in fb["outputs"] if o["scale"] == "3x"][0]
        svg = os.path.join(FALLBACK_SVG_DIR, aid + ".svg")
        col_fb = ('<div class="col"><h4>SVG fallback %s</h4><div class="tiles">%s</div>'
                  '<small>@3x export %s px (%s) · <a href="%s" style="color:var(--muted)">SVG source</a> · '
                  'original work, dev/QA only</small></div>'
                  % (badge("fallback"), tiles_for(os.path.join(ROOT, f3["file"]), aid + " fallback"),
                     f3["pixels"], kb(f3["bytes"]), html.escape(rel(svg))))
    else:
        col_fb = '<div class="col"><h4>SVG fallback %s</h4><div class="empty">no fallback</div></div>' % badge("not delivered")
    # 3. final master
    mp = master_path(aid)
    if mp:
        w, h = png_size(mp)
        col_fin = ('<div class="col"><h4>Final master %s</h4><div class="tiles">%s</div>'
                   '<small>%s · %d×%d px · validate with import_masters.swift --check</small></div>'
                   % (badge("final" if readiness == "final" else "provisional"), tiles_for(mp, aid + " master"),
                      html.escape(rel(mp)), w, h))
    else:
        col_fin = ('<div class="col"><h4>Final master %s</h4><div class="empty">not delivered yet<br>'
                   '(drop <code>%s.png</code> into <code>design/cosmetics/masters/</code>)</div></div>'
                   % (badge("not delivered"), html.escape(aid)))
    return """
<div class="card" id="art-{id}">
  <h3><code>{id}</code> {badge}</h3>
  <div class="cmp">{cur}{fb}{fin}</div>
  <dl>
    <dt>Collection</dt><dd>{collection}</dd>
    <dt>Slot · field</dt><dd><code>{slot}</code> · <code>{field}</code> ({role})</dd>
    <dt>Gameplay</dt><dd>{usage}</dd>
  </dl>
  {notes}
</div>""".format(id=html.escape(aid), badge=badge(readiness), cur=col_cur, fb=col_fb, fin=col_fin,
                 collection=html.escape(COLLECTION_NAMES.get(asset["collection"], asset["collection"])),
                 slot=asset["slot"], field=asset["catalogField"], role=html.escape(asset.get("role", "")),
                 usage=html.escape(usage), notes=notes_box(aid, "art", ART_DECISIONS))


def audio_rows(sounds):
    rows = []
    for s in sounds:
        caf = caf_path(s)
        wav = wav_path(s)
        unused = s["event"] == "tap"
        status = STATUS_LABEL.get(s["status"], s["status"])
        if unused:
            status = "unused · " + status
        rows.append("""
<tr id="snd-{id}">
  <td><code>{id}</code><br><span style="color:var(--muted)">{desc}</span></td>
  <td>{event}{variant}</td>
  <td>{trigger}</td>
  <td>{ms:.0f} ms</td>
  <td>{size}</td>
  <td><span class="pill{cls}">{status}</span></td>
  <td><audio controls preload="none" src="{wav}"></audio><br><a href="{caf}" style="color:var(--muted);font-size:12px">original .caf</a></td>
  <td>{notes}</td>
</tr>""".format(notes=notes_box(s["id"], "sound", SOUND_DECISIONS),id=html.escape(s["id"]), desc=html.escape(AUDIO_DESCRIPTION.get((s["pack"], s["event"]), "")),
                event=html.escape(s["event"]),
                variant=" v%d" % s["variant"] if s["event"] in ("good", "great") else "",
                trigger=html.escape(AUDIO_TRIGGER[s["event"]]), ms=s["durationMs"], size=kb(s["bytes"]),
                cls=" unused" if unused else " synth", status=html.escape(status),
                wav=html.escape(rel(wav)), caf=html.escape(rel(caf))))
    return "".join(rows)


def build_html(art, audio):
    produced = [a for a in art["assets"] if a.get("outputs")]
    not_produced = [a for a in art["assets"] if not a.get("outputs")]
    sounds = audio["sounds"]
    by_pack = {p: sorted([s for s in sounds if s["pack"] == p],
                         key=lambda s: (EVENT_ORDER.index(s["event"]), s["variant"])) for p in PACK_ORDER}
    unused = [s for s in sounds if s["event"] == "tap"]

    n_fb = sum(1 for a in produced if a.get("fallback"))
    n_master = sum(1 for a in produced if master_path(a["id"]))
    n_final = sum(1 for a in produced if a["readiness"] == "final")
    loud = ""
    if os.path.isfile(LOUDNESS_REPORT):
        with open(LOUDNESS_REPORT) as f:
            lr = json.load(f)
        loud = (" Loudness/peak check (<code>scripts/audio/check_loudness.py</code>): <strong>%s</strong>, "
                "%d failure(s), %d warning(s) — see <code>design/cosmetics/audio_loudness_report.md</code>."
                % ("PASS" if lr["pass"] else "FAIL", len(lr["failures"]), len(lr["warnings"])))
    parts = ["""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Cosmetic Studio Review</title><style>%s</style></head><body><main>
<h1>Cosmetic Studio — art &amp; audio review</h1>
<p>PerfectTap Cosmetic Studio (Quack Attack, Purrfect Tap, Boom Mode), release 1.2.0. Generated by
<code>scripts/cosmetics/build_review_page.py</code> from <code>design/cosmetics/asset_manifest.json</code> and
<code>ios/PerfectTap/Resources/Sounds/audio_manifest.json</code>. Fully offline: open this file in Safari or Chrome.</p>
<div class="banner"><strong>Nothing on this page is owner-approved yet.</strong> %d of %d graphics are marked final.
The app currently ships the <strong>provisional</strong> cut-outs from the ChatGPT-generated concept sheet
(<code>design/cosmetics/source/theme_event_sheet_v1.webp</code>), which are soft at @3x.
%d original <strong>SVG fallbacks</strong> exist for dev/QA only (not in the app; switching needs owner approval).
%d final master(s) delivered so far. Temporary art must not ship in an RC without owner approval.
The %d sounds are <strong>original procedural synthesis</strong> (<code>scripts/audio/generate_sound_packs.py</code>
v%s, seed %d) — the “duck” and “cat” voices are synthesized approximations, <strong>not animal recordings</strong>.%s</div>
<div class="toolbar"><button id="export-notes" type="button">Export notes (JSON)</button>
<button id="clear-notes" type="button" style="background:#2a2a3a;color:var(--text)">Clear notes</button>
<span id="note-count"></span></div>
<h2 id="how">How to review / what to decide</h2>
<ol>
<li><strong>Art.</strong> Each graphic shows three columns: the <em>current catalog</em> asset (what the app ships today),
the <em>SVG fallback</em>, and the <em>final master</em> once delivered. Check each on the dark tile (how the game shows
it) and on the checkerboard (halo, cut-off edges). Pick a decision per graphic. Final masters go through
<code>swift scripts/cosmetics/import_masters.swift --source design/cosmetics/masters --check</code> first
(spec: <code>docs/cosmetics/PRODUCTION_ART_CHECKLIST.md</code>).</li>
<li><strong>Audio.</strong> Listen on an iPhone speaker <em>and</em> headphones if you can (a laptop browser is a
rough guide only). The “Gameplay trigger” column says exactly when each sound plays. Pick a decision per sound.</li>
<li><strong>Unused <code>_tap</code> sounds.</strong> Decide: <em>remove</em> them, or keep them for a future deliberate
tap layer (gameplay change, separate decision).</li>
<li><strong>Rights.</strong> See <code>docs/cosmetics/ART_PROVENANCE.md</code> (owner attestation still unsigned).
The sounds and SVG fallbacks are original project work.</li>
</ol>
<p>Decisions and notes are saved in <strong>this browser only</strong> (localStorage). Use <em>Export notes</em> to
download them as JSON and send the file back; they are not an approval by themselves.</p>
""" % (CSS, n_final, len(produced), n_fb, n_master, len(sounds), audio.get("generatorVersion", 1),
       audio["masterSeed"], loud)]

    parts.append('<h2 id="art">Graphics (%d produced)</h2>' % len(produced))
    for coll in PACK_ORDER:
        items = [a for a in produced if a["collection"] == coll]
        parts.append('<h3>%s</h3><div class="grid">%s</div>'
                     % (html.escape(COLLECTION_NAMES[coll]), "".join(art_card(a) for a in items)))

    parts.append('<h3 id="not-produced">Optional button backgrounds (not produced — native rendering)</h3>'
                 '<div class="tablewrap"><table><tr><th>Asset id (reserved)</th><th>Collection</th><th>Field</th>'
                 '<th>Why not produced</th><th>If commissioned</th></tr>')
    for a in not_produced:
        parts.append('<tr><td><code>%s</code></td><td>%s</td><td><code>%s</code></td><td>%s</td><td>%s</td></tr>'
                     % (html.escape(a["id"]), html.escape(COLLECTION_NAMES[a["collection"]]), a["catalogField"],
                        html.escape(a["reason"]), html.escape(a["replacementSpec"])))
    parts.append("</table></div>")

    parts.append('<h2 id="audio">Sounds (%d files, %s)</h2>' % (len(sounds), kb(audio["totalBytes"])))
    parts.append("<p>Players are browser-playable WAV copies (<code>afconvert -f WAVE -d LEI16</code>, same samples) in "
                 "<code>design/cosmetics/review/audio/</code>; “original .caf” links to the file the app ships. "
                 "The Classic pack has no files (built-in tones, unchanged).</p>")
    head = ('<div class="tablewrap"><table><tr><th>Sound</th><th>Event</th><th>Gameplay trigger</th><th>Duration</th>'
            '<th>Size (CAF)</th><th>Status</th><th>Listen</th><th>Decision · note</th></tr>')
    for p in PACK_ORDER:
        total = sum(s["bytes"] for s in by_pack[p])
        parts.append('<h3>%s <span style="color:var(--muted);font-weight:400">(<code>%s</code>, %d files, %s)</span></h3>'
                     % (html.escape(COLLECTION_NAMES[p]), p, len(by_pack[p]), kb(total)))
        parts.append(head + audio_rows(by_pack[p]) + "</table></div>")

    parts.append('<h2 id="unused">Unused sounds (%d) — owner decision</h2>' % len(unused))
    parts.append("<p>Gameplay never plays the <code>tap</code> event (every scored tap has a grade), and since QA-08 "
                 "the Preview Studio tap button plays what a real GOOD tap plays. These files ship in the app but are "
                 "never heard: <strong>unused — candidate for removal or for a future deliberate tap layer (owner "
                 "decision)</strong>. Total %s.</p><ul>" % kb(sum(s["bytes"] for s in unused)))
    for s in unused:
        parts.append('<li><a href="#snd-%s"><code>%s</code></a> — %s</li>'
                     % (html.escape(s["id"]), html.escape(s["id"]), html.escape(AUDIO_DESCRIPTION[(s["pack"], "tap")])))
    parts.append("</ul>")

    parts.append("""<footer>Regenerate: <code>python3 scripts/cosmetics/build_review_page.py</code> (macOS, needs
<code>afconvert</code>) · validate only: <code>--check</code>. Audio reproducibility:
<code>python3 scripts/audio/generate_sound_packs.py --check</code>. Docs: <code>docs/cosmetics/ASSET_MANIFEST.md</code>,
<code>docs/cosmetics/AUDIO_MANIFEST.md</code>, <code>docs/cosmetics/AUDIO_POLICY.md</code>.</footer>
</main><script>%s</script></body></html>
""" % JS)
    return "".join(parts)


# ---------------------------------------------------------------- validation

class RefCollector(HTMLParser):
    VOID = {"meta", "img", "br", "input", "link", "source", "hr"}

    def __init__(self):
        super().__init__()
        self.refs, self.stack, self.errors = [], [], []

    def handle_starttag(self, tag, attrs):
        for k, v in attrs:
            if k in ("src", "href") and v and not v.startswith("#"):
                self.refs.append(v)
        if tag not in self.VOID:
            self.stack.append(tag)

    def handle_endtag(self, tag):
        if tag in self.VOID:
            return
        if not self.stack or self.stack[-1] != tag:
            self.errors.append("unbalanced </%s> (open: %s)" % (tag, self.stack[-3:]))
        else:
            self.stack.pop()


def re_external(text):
    import re
    return re.search(r'(src|href)="(https?:)?//', text) is not None


def validate(page_path, audio, art):
    with open(page_path, encoding="utf-8") as f:
        text = f.read()
    p = RefCollector()
    p.feed(text)
    errors = list(p.errors)
    if p.stack:
        errors.append("unclosed tags: %s" % p.stack)
    missing = [r for r in p.refs if not os.path.isfile(os.path.normpath(os.path.join(OUT_DIR, r)))]
    errors += ["missing file: %s" % m for m in missing]
    wavs = [r for r in p.refs if r.endswith(".wav")]
    cafs = [r for r in p.refs if r.endswith(".caf")]
    pngs = set(r for r in p.refs if r.endswith(".png"))
    if len(wavs) != len(audio["sounds"]) or len(cafs) != len(audio["sounds"]):
        errors.append("expected %d wav + caf refs, got %d / %d" % (len(audio["sounds"]), len(wavs), len(cafs)))
    expected_png = sum(len(a.get("outputs", [])) // 2 for a in art["assets"])            # catalog @3x
    expected_png += sum(1 for a in art["assets"] if a.get("fallback"))                     # fallback @3x
    expected_png += sum(1 for a in art["assets"] if a.get("outputs") and master_path(a["id"]))
    if re_external(text):
        errors.append("page references an external URL (must be fully offline)")
    items = text.count('data-item="')
    if items != len(audio["sounds"]) + sum(1 for a in art["assets"] if a.get("outputs")):
        errors.append("expected one notes box per graphic and sound, got %d" % items)
    if len(pngs) != expected_png:
        errors.append("expected %d distinct PNGs, got %d" % (expected_png, len(pngs)))
    for r in wavs:   # WAV header sanity: RIFF/WAVE, PCM 16-bit mono 44.1 kHz
        with open(os.path.normpath(os.path.join(OUT_DIR, r)), "rb") as f:
            h = f.read(36)
        if h[:4] != b"RIFF" or h[8:12] != b"WAVE":
            errors.append("not a WAV: %s" % r)
        elif struct.unpack("<HHI", h[20:28]) != (1, 1, 44100) or struct.unpack("<H", h[34:36])[0] != 16:
            errors.append("unexpected WAV format: %s" % r)
    wav_bytes = sum(os.path.getsize(os.path.join(WAV_DIR, n)) for n in os.listdir(WAV_DIR)
                    if n.endswith(".wav")) if os.path.isdir(WAV_DIR) else 0
    return errors, {"refs": len(p.refs), "png": len(pngs), "wav": len(wavs), "caf": len(cafs), "wavBytes": wav_bytes}


def main():
    art, audio = load()
    page = os.path.join(OUT_DIR, "index.html")
    if "--check" not in sys.argv:
        os.makedirs(OUT_DIR, exist_ok=True)
        if "--no-wav" not in sys.argv:
            convert_wavs(audio)
        with open(page, "w", encoding="utf-8") as f:
            f.write(build_html(art, audio))
    errors, stats = validate(page, audio, art)
    print("review page: %s" % os.path.relpath(page, ROOT))
    print("references: %(refs)d (PNG %(png)d, WAV %(wav)d, CAF %(caf)d); WAV total %(wavBytes)d bytes" % stats)
    if errors:
        print("\n".join("ERROR: " + e for e in errors))
        sys.exit(1)
    print("OK: HTML balanced, every referenced file exists")


if __name__ == "__main__":
    main()
