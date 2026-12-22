#!/usr/bin/env python3
"""Art intake: check delivered masters / SVGs and build the owner's review sheet (PerfectTap 1.2.1).

Python 3 standard library only. Local, no network.

Scans
  design/art/masters/*.png   raster masters (1024 x 1024 PNG, no text)
  design/art/vector/*.svg    vector sources

and checks every file against docs/art/manifest.json:
  - the file name (without extension) is a manifest id;
  - the file type matches the asset kind (raster -> .png, vector -> .svg);
  - raster: a real PNG (signature + IHDR) of exactly 1024 x 1024 px;
  - vector: well-formed XML, root <svg> in the SVG namespace, a square viewBox,
    no DOCTYPE / entities, and none of <text>, <tspan>, <textPath>, <image>,
    <script>, <foreignObject>; no event attributes (on*), no external or data:
    hrefs, no url(...) other than url(#local), no javascript:.
It reports unknown files, group A ids with no delivery yet, and assets whose
status claims a master that is missing or no longer valid.

With --mark, every passing asset whose status is `not-started` or `concept-only`
moves to `master-received` (never further: only scripts/art/approve.py sets
`approved`, and only after the owner's explicit approval). The file's SHA-256 is
recorded in the manifest provenance so approve.py can prove the approved file is
the reviewed file. ArtCatalog.swift is kept in step and docs/art/ASSET_MANIFEST.md
is regenerated (validate_manifest.py --write-md). If the result does not validate,
every change is rolled back.

Every run (unless --no-review) writes design/art/review/index.html: a
self-contained review sheet (no JavaScript, relative image paths) that shows each
delivered group A asset by subgroup A1-A12 at 24 / 32 / 64 / 120 pt on the app
background and on a card, with its id, label, status and intake result, and a
per-subgroup checklist for the owner.

Usage:
  python3 scripts/art/intake.py            # check + review sheet, no manifest change
  python3 scripts/art/intake.py --mark     # also move passing assets to master-received
  python3 scripts/art/intake.py --strict   # also fail while any group A file is missing

Exit code 0 when every delivered file passes (and, with --strict, nothing is missing).
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import html
import json
import os
import re
import struct
import sys
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import validate_manifest as vm  # noqa: E402

MASTERS = "design/art/masters"
VECTORS = "design/art/vector"
REVIEW = "design/art/review/index.html"
MASTER_PX = 1024
MAX_SVG_BYTES = 256 * 1024
INTAKE_FROM = {"not-started", "concept-only"}
RECEIVED = "master-received"
IGNORED_FILES = {".gitkeep", ".DS_Store"}
SOURCES = ((MASTERS, ".png", "raster"), (VECTORS, ".svg", "vector"))

SVG_NS = "http://www.w3.org/2000/svg"
FORBIDDEN_SVG = {"text", "tspan", "textPath", "image", "script", "foreignObject", "iframe",
                 "video", "audio", "canvas", "object", "embed", "feImage"}
PNG_SIG = b"\x89PNG\r\n\x1a\n"

BG_BASE = "#0A0A0F"   # design/tokens: color.background.base
BG_CARD = "#222227"   # design/tokens: color.background.surface2 (cards, sheets)
GOLD = "#FABA42"
ORANGE = "#FF8A1F"
PREVIEW_PT = (24, 32, 64, 120)


# ------------------------------------------------------------------ file checks
def png_size(path: str) -> tuple[int, int]:
    """(width, height) from the PNG IHDR chunk. ValueError if it is not a PNG."""
    with open(path, "rb") as f:
        head = f.read(33)
    if len(head) < 33 or head[:8] != PNG_SIG:
        raise ValueError("not a PNG file (bad signature)")
    length, ctype = struct.unpack(">I4s", head[8:16])
    if ctype != b"IHDR" or length != 13:
        raise ValueError("not a PNG file (first chunk is not IHDR)")
    width, height = struct.unpack(">II", head[16:24])
    return width, height


def check_png(path: str) -> list[str]:
    try:
        w, h = png_size(path)
    except (OSError, ValueError) as e:
        return [str(e)]
    if (w, h) != (MASTER_PX, MASTER_PX):
        return [f"master must be {MASTER_PX}x{MASTER_PX} px, got {w}x{h}"]
    return []


def _local(tag: str) -> tuple[str, str]:
    if tag.startswith("{"):
        ns, _, name = tag[1:].partition("}")
        return ns, name
    return "", tag


class _Element:
    """Minimal ElementTree-like node used by the fallback parser."""

    def __init__(self, tag: str, attrib: dict) -> None:
        self.tag, self.attrib, self.children, self.text = tag, attrib, [], ""

    def get(self, key: str, default=None):
        return self.attrib.get(key, default)

    def iter(self):
        yield self
        for c in self.children:
            yield from c.iter()


_XML_NAME = r"[A-Za-z_][\w.\-]*(?::[A-Za-z_][\w.\-]*)?"
_XML_TOKEN = re.compile(
    r"(?P<comment><!--.*?-->)|(?P<cdata><!\[CDATA\[.*?\]\]>)|(?P<pi><\?.*?\?>)|(?P<decl><![^>]*>)"
    r"|</\s*(?P<close>" + _XML_NAME + r")\s*>"
    r"|<(?P<open>" + _XML_NAME + r")(?P<attrs>(?:\s+" + _XML_NAME + r"\s*=\s*(?:\"[^\"<]*\"|'[^'<]*'))*)\s*(?P<empty>/?)>"
    r"|(?P<text>[^<]+)|(?P<bad><)", re.S)
_XML_ATTR = re.compile(r"(" + _XML_NAME + r")\s*=\s*(\"[^\"]*\"|'[^']*')")
_XML_ENTITY = re.compile(r"&(?!(?:amp|lt|gt|quot|apos|#[0-9]+|#x[0-9A-Fa-f]+);)")
_XML_NS = "http://www.w3.org/XML/1998/namespace"


def parse_xml_fallback(data: bytes) -> _Element:
    """Strict, small XML parser for SVG files, used when pyexpat is unavailable
    (some Homebrew Python builds ship a pyexpat that cannot load). ValueError if malformed."""
    import html as _html
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as e:
        raise ValueError(f"not UTF-8 ({e})") from None
    stack: list[tuple[_Element, dict]] = []
    root: _Element | None = None
    pos = 0
    for mm in _XML_TOKEN.finditer(text):
        if mm.start() != pos:
            raise ValueError(f"unexpected content at offset {pos}")
        pos = mm.end()
        if mm.group("bad"):
            raise ValueError(f"stray '<' at offset {mm.start()}")
        if mm.group("text") is not None:
            chunk = mm.group("text")
            if _XML_ENTITY.search(chunk):
                raise ValueError("undefined entity or bare '&'")
            if stack:
                stack[-1][0].text += _html.unescape(chunk)
            elif chunk.strip():
                raise ValueError("text outside the root element")
            continue
        if mm.group("comment") or mm.group("pi"):
            continue
        if mm.group("decl"):
            raise ValueError("DOCTYPE / declarations are not allowed")
        if mm.group("cdata"):
            if not stack:
                raise ValueError("CDATA outside the root element")
            stack[-1][0].text += mm.group("cdata")[9:-3]
            continue
        if mm.group("close"):
            if not stack:
                raise ValueError(f"unexpected </{mm.group('close')}>")
            el, _ = stack.pop()
            if el.qname != mm.group("close"):
                raise ValueError(f"</{mm.group('close')}> does not close <{el.qname}>")
            continue
        qname = mm.group("open")
        raw: dict[str, str] = {}
        for name, val in _XML_ATTR.findall(mm.group("attrs") or ""):
            if name in raw:
                raise ValueError(f"duplicate attribute {name}")
            value = val[1:-1]
            if _XML_ENTITY.search(value):
                raise ValueError("undefined entity or bare '&' in an attribute")
            raw[name] = _html.unescape(value)
        ns = dict(stack[-1][1]) if stack else {"xml": _XML_NS}
        for name, value in raw.items():
            if name == "xmlns":
                ns[""] = value
            elif name.startswith("xmlns:"):
                ns[name[6:]] = value

        def resolve(name: str, default_ns: bool) -> str:
            if ":" in name:
                prefix, local = name.split(":", 1)
                if prefix not in ns:
                    raise ValueError(f"unbound namespace prefix {prefix!r}")
                return "{%s}%s" % (ns[prefix], local)
            return "{%s}%s" % (ns[""], name) if default_ns and ns.get("") else name

        attrib = {resolve(k, False): v for k, v in raw.items() if k != "xmlns" and not k.startswith("xmlns:")}
        el = _Element(resolve(qname, True), attrib)
        el.qname = qname
        if stack:
            stack[-1][0].children.append(el)
        elif root is None:
            root = el
        else:
            raise ValueError("more than one root element")
        if not mm.group("empty"):
            stack.append((el, ns))
    if pos != len(text):
        raise ValueError(f"unexpected content at offset {pos}")
    if stack:
        raise ValueError(f"<{stack[-1][0].qname}> is not closed")
    if root is None:
        raise ValueError("no root element")
    return root


def parse_xml(data: bytes):
    """ElementTree when pyexpat works, otherwise the strict fallback parser. ValueError if malformed."""
    try:
        return ET.fromstring(data)
    except ET.ParseError as e:
        raise ValueError(str(e)) from None
    except ImportError:
        return parse_xml_fallback(data)


def _bad_url(value: str) -> bool:
    return any(not u.strip().strip("'\"").startswith("#") for u in re.findall(r"url\(([^)]*)\)", value))


def check_svg(path: str) -> list[str]:
    try:
        with open(path, "rb") as f:
            data = f.read(MAX_SVG_BYTES + 1)
    except OSError as e:
        return [f"cannot read ({e})"]
    if len(data) > MAX_SVG_BYTES:
        return [f"SVG is larger than {MAX_SVG_BYTES // 1024} KB"]
    text = data.decode("utf-8", errors="replace")
    if re.search(r"<!DOCTYPE|<!ENTITY", text, flags=re.I):
        return ["DOCTYPE / ENTITY declarations are not allowed"]
    try:
        root = parse_xml(data)
    except ValueError as e:
        return [f"not well-formed XML ({e})"]
    problems: list[str] = []
    ns, name = _local(root.tag)
    if name != "svg" or ns != SVG_NS:
        problems.append("root element must be <svg> in the SVG namespace")
    vb = root.get("viewBox")
    nums = re.split(r"[\s,]+", vb.strip()) if vb else []
    try:
        vals = [float(n) for n in nums]
    except ValueError:
        vals = []
    if len(vals) != 4 or vals[2] <= 0 or vals[3] <= 0:
        problems.append("missing or invalid viewBox")
    elif vals[2] != vals[3]:
        problems.append(f"viewBox must be square (icons display in a square), got {vals[2]:g}x{vals[3]:g}")
    for el in root.iter():
        if not isinstance(el.tag, str):
            continue
        _, tag = _local(el.tag)
        if tag in FORBIDDEN_SVG:
            problems.append(f"<{tag}> is not allowed (no text, raster images or scripts)")
        if tag == "style" and el.text and (_bad_url(el.text) or "@import" in el.text):
            problems.append("<style> may not import or load external resources")
        for attr, value in el.attrib.items():
            _, aname = _local(attr)
            low = value.strip().lower()
            if aname.lower().startswith("on"):
                problems.append(f"event attribute {aname} is not allowed")
            elif aname == "href" and not value.strip().startswith("#"):
                problems.append(f"external href {value!r} is not allowed (only #local)")
            elif "javascript:" in low or "data:" in low:
                problems.append(f"{aname} uses a javascript:/data: URI")
            elif _bad_url(value):
                problems.append(f"{aname} references an external url(...)")
    return sorted(set(problems))


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def master_rel(asset: dict) -> str | None:
    if asset.get("kind") == "raster":
        return f"{MASTERS}/{asset['id']}.png"
    if asset.get("kind") == "vector":
        return f"{VECTORS}/{asset['id']}.svg"
    return None


def check_asset_file(root: str, asset: dict) -> tuple[list[str], str | None]:
    """Intake problems for an asset's expected master file, and its SHA-256 if it exists."""
    rel = master_rel(asset)
    if rel is None:
        return [f"kind {asset.get('kind')} has no master file"], None
    full = os.path.join(root, rel)
    if not os.path.isfile(full):
        return [f"missing {rel}"], None
    problems = check_png(full) if asset["kind"] == "raster" else check_svg(full)
    return problems, sha256(full)


# ------------------------------------------------------------------------- scan
def load_manifest(root: str) -> dict:
    return json.loads(vm.read_text(os.path.join(root, vm.MANIFEST)))


def manifest_text(m: dict) -> str:
    return json.dumps(m, indent=2, ensure_ascii=False) + "\n"


def scan(root: str, m: dict) -> dict:
    by_id = {a["id"]: a for a in m["assets"]}
    results: list[dict] = []
    unknown: list[tuple[str, str]] = []
    for folder, ext, kind in SOURCES:
        full_dir = os.path.join(root, folder)
        names = sorted(os.listdir(full_dir)) if os.path.isdir(full_dir) else []
        for name in names:
            if name in IGNORED_FILES:
                continue
            rel = f"{folder}/{name}"
            if not os.path.isfile(os.path.join(full_dir, name)):
                unknown.append((rel, "not a regular file"))
                continue
            stem, e = os.path.splitext(name)
            if e != ext:
                unknown.append((rel, f"unexpected file type; {folder} only takes <asset_id>{ext}"))
                continue
            if stem not in by_id:
                unknown.append((rel, "file name is not an asset id in docs/art/manifest.json"))
                continue
            a = by_id[stem]
            if a["kind"] != kind:
                problems = [f"{stem} is a {a['kind']} asset; this {kind} file does not belong in {folder}"]
                digest = None
            else:
                problems, digest = check_asset_file(root, a)
            results.append({"id": stem, "rel": rel, "asset": a, "problems": problems, "sha256": digest})
    delivered_ok = {r["id"] for r in results if not r["problems"]}
    delivered = {r["id"] for r in results}
    missing = [a["id"] for a in m["assets"] if a["group"] == "A" and a["id"] not in delivered]
    inconsistent: list[str] = []
    for a in m["assets"]:
        if a["status"] in (RECEIVED, *vm.APPROVED) and a["id"] not in delivered_ok:
            inconsistent.append(f"{a['id']}: status {a['status']} but its master is missing or fails intake")
        recorded = (a.get("provenance") or {}).get("master_sha256")
        if a["status"] in vm.APPROVED and recorded:
            now = next((r["sha256"] for r in results if r["id"] == a["id"] and not r["problems"]), None)
            if now and now != recorded:
                inconsistent.append(f"{a['id']}: approved file changed after approval (sha256 differs)")
    return {"results": results, "unknown": unknown, "missing": missing, "inconsistent": inconsistent}


# ------------------------------------------------------------------- mark/swift
SWIFT_STATUS_CASE = {v: k for k, v in vm.SWIFT_STATUS.items()}


def set_swift_status(src: str, aid: str, status: str) -> str:
    """Change the status of one ArtEntry row. ValueError unless exactly one row matches."""
    case = vm.camel(aid)
    pat = re.compile(r'(ArtEntry\(\s*\.' + re.escape(case) + r'\s*,\s*\.\w+\s*,\s*"[^"]+"\s*,\s*\.\w+\s*,\s*)\.\w+(\s*,)')
    new, n = pat.subn(lambda mm: mm.group(1) + "." + SWIFT_STATUS_CASE[status] + mm.group(2), src)
    if n != 1:
        raise ValueError(f"ArtCatalog.swift: expected one ArtEntry row for .{case}, found {n}")
    return new


class Snapshot:
    """Remember files before a change so a failed run can restore them exactly."""

    def __init__(self, root: str, rels) -> None:
        self.root = root
        self.saved = {rel: (vm.read_text(os.path.join(root, rel)) if os.path.isfile(os.path.join(root, rel)) else None)
                      for rel in rels}

    def restore(self) -> None:
        for rel, text in self.saved.items():
            path = os.path.join(self.root, rel)
            if text is None:
                if os.path.exists(path):
                    os.remove(path)
            else:
                vm.write_text(path, text)


def apply_statuses(root: str, m: dict, changes: dict[str, str]) -> list[str]:
    """Write manifest (already mutated in m), Swift statuses and ASSET_MANIFEST.md, then validate.
    Rolls back and returns the validation errors on failure."""
    snap = Snapshot(root, (vm.MANIFEST, vm.CATALOG_SWIFT, vm.MANIFEST_MD))
    try:
        swift = vm.read_text(os.path.join(root, vm.CATALOG_SWIFT))
        for aid, status in changes.items():
            swift = set_swift_status(swift, aid, status)
        vm.write_text(os.path.join(root, vm.MANIFEST), manifest_text(m))
        vm.write_text(os.path.join(root, vm.CATALOG_SWIFT), swift)
        errors, _ = vm.validate(root, write_md=True)
    except (OSError, ValueError) as e:
        errors = [str(e)]
    if errors:
        snap.restore()
    return errors


def mark(root: str, m: dict, found: dict, today: str) -> tuple[list[str], list[str], list[str]]:
    """Move passing assets to master-received. Returns (marked, refreshed, errors)."""
    by_id = {a["id"]: a for a in m["assets"]}
    marked, refreshed, errors = [], [], []
    changes: dict[str, str] = {}
    for r in found["results"]:
        if r["problems"]:
            continue
        a = by_id[r["id"]]
        prov = a.setdefault("provenance", {})
        if a["status"] in INTAKE_FROM:
            a["status"] = RECEIVED
            prov.update(master_file=r["rel"], master_sha256=r["sha256"], received_on=today)
            changes[a["id"]] = RECEIVED
            marked.append(a["id"])
        elif a["status"] == RECEIVED and prov.get("master_sha256") != r["sha256"]:
            # A new version of a not-yet-approved master: record it so approval covers this file.
            prov.update(master_file=r["rel"], master_sha256=r["sha256"], received_on=today)
            refreshed.append(a["id"])
    if not marked and not refreshed:
        return marked, refreshed, errors
    errors = apply_statuses(root, m, changes)
    if errors:
        return [], [], errors
    return marked, refreshed, errors


# --------------------------------------------------------------- review sheet
GENERAL_CHECKS = [
    "No text, letters, digits or logos of other brands anywhere in the image",
    "Original art: no emoji, clip-art, stock, or resemblance to existing characters / IP",
    "Readable at the smallest size shown (24 pt), on black and on a card",
    "Consistent style with the rest of this subgroup and with the brand (black #0A0A0F, gold #FABA42, orange #FF8A1F)",
    "Transparent background with clean edges (avatars excepted)",
]
SUBGROUP_CHECKS = {
    "A1": ["Character + square background fills the whole square; still reads inside the circular crop "
           "(the ring is drawn in code)",
           "Each avatar is clearly different from the others; King is a real king, Devil a stylised devil"],
    "A2": ["Coins are original (no real currency, no symbols or numbers on the face)"],
    "A3": ["Pack sizes read by the amount of coins, not by digits; Remove Ads is clear without words"],
    "A4": ["Gold / silver / bronze are distinguishable by colour alone at 32 pt"],
    "A5": ["Victory / defeat / draw read at a glance; defeat is gentle, not mocking"],
    "A6": ["revive_second_chance (O4) replaces the skull emoji in the Revive modal: game-screen "
           "visual approval given 2026-12-19; a new master needs a new one"],
    "A7": ["Empty states are calm and friendly; nothing looks like an error unless it is (offline)"],
    "A8": ["Each tutorial image matches its step (target, perfect, combo, coins, modes)"],
    "A9": ["The mark matches the existing PerfectTap logo and works without the wordmark"],
    "A10": ["Each mode icon is distinguishable from the other 15 at 24 pt",
            "Vector candidates drawn by the art agent: confirm you accept them as original work"],
    "A11": ["Glyphs display at 20 pt: check the 24 pt column first",
            "Vector candidates drawn by the art agent: confirm you accept them as original work"],
    "A12": ["The unlocked frame leaves the centre free for a glyph; locked reads as locked",
            "Vector candidates drawn by the art agent: confirm you accept them as original work"],
}

CSS = f"""
:root {{ color-scheme: dark; }}
* {{ box-sizing: border-box; }}
body {{ margin: 0; background: {BG_BASE}; color: #EDEDF2; font: 14px/1.45 -apple-system, BlinkMacSystemFont,
  "Segoe UI", sans-serif; }}
main {{ max-width: 1180px; margin: 0 auto; padding: 32px 24px 64px; }}
h1 {{ font-size: 26px; margin: 0 0 4px; }}
h2 {{ font-size: 20px; margin: 48px 0 4px; padding-top: 16px; border-top: 1px solid #2c2c33; }}
h2 small, .muted {{ color: #9a9aa6; font-weight: 400; }}
code {{ font: 12.5px ui-monospace, SFMono-Regular, Menlo, monospace; color: {GOLD}; }}
.note {{ background: #16161B; border-left: 3px solid {ORANGE}; padding: 10px 14px; margin: 14px 0; }}
.toc a {{ color: {GOLD}; margin-right: 10px; text-decoration: none; }}
.asset {{ display: grid; grid-template-columns: 250px 1fr; gap: 16px; padding: 14px 0;
  border-bottom: 1px solid #1d1d23; }}
.meta div {{ margin-bottom: 2px; }}
.status {{ display: inline-block; padding: 1px 8px; border-radius: 10px; font-size: 12px; background: #2a2a31; }}
.status.master-received {{ background: #3a2a0c; color: {GOLD}; }}
.status.approved, .status.active {{ background: #10301c; color: #6fdc8c; }}
.problem {{ color: #ff6b6b; }}
.ok {{ color: #6fdc8c; }}
.strips {{ display: grid; gap: 10px; }}
.strip {{ display: flex; align-items: flex-end; gap: 22px; padding: 16px 18px; border-radius: 14px; }}
.strip.base {{ background: {BG_BASE}; border: 1px solid #1d1d23; }}
.strip.card {{ background: {BG_CARD}; }}
.strip figure {{ margin: 0; text-align: center; }}
.strip figcaption {{ font-size: 11px; color: #8a8a96; margin-top: 4px; }}
.strip img {{ display: block; }}
.strip img.circle {{ border-radius: 50%; }}
.checklist {{ background: #16161B; border-radius: 12px; padding: 12px 18px; margin-top: 14px; }}
.checklist li {{ list-style: none; margin: 4px 0; }}
.missing {{ color: #c9a46a; }}
"""


def _img(src: str, pt: int, cls: str = "") -> str:
    c = f' class="{cls}"' if cls else ""
    return (f'<figure><img{c} src="{html.escape(src)}" width="{pt}" height="{pt}" alt="">'
            f"<figcaption>{pt} pt</figcaption></figure>")


def render_review(m: dict, found: dict) -> str:
    """Self-contained HTML (no scripts, no network). Image paths are relative to design/art/review/."""
    groups = m["groups"]
    res_by_id = {r["id"]: r for r in found["results"] if r["asset"]["kind"] in ("raster", "vector")}
    a_assets = [a for a in m["assets"] if a["group"] == "A"]
    delivered = [a for a in a_assets if a["id"] in res_by_id]
    passing = [a for a in delivered if not res_by_id[a["id"]]["problems"]]
    by_status: dict[str, int] = {}
    for a in a_assets:
        by_status[a["status"]] = by_status.get(a["status"], 0) + 1
    out = ["<!DOCTYPE html>", '<html lang="en">', "<head>", '<meta charset="utf-8">',
           '<meta name="viewport" content="width=device-width, initial-scale=1">',
           "<title>PerfectTap 1.2.1 art review</title>", f"<style>{CSS}</style>", "</head>", "<body>", "<main>",
           "<h1>PerfectTap 1.2.1 art review</h1>",
           "<p class=\"muted\">Generated by <code>scripts/art/intake.py</code> from "
           "<code>docs/art/manifest.json</code>. Images load from <code>design/art/masters</code> and "
           "<code>design/art/vector</code> next to this folder.</p>",
           f"<p>Group A: <b>{len(delivered)}</b> of {len(a_assets)} delivered, <b>{len(passing)}</b> pass intake. "
           "Status: " + ", ".join(f"{k} {v}" for k, v in sorted(by_status.items())) + ".</p>",
           '<div class="note"><b>This sheet is not an approval.</b> Approval happens only by the owner\'s explicit '
           "message, per subgroup. After that message, <code>scripts/art/approve.py</code> records it "
           "(manifest, ArtCatalog.swift, ART_PROVENANCE.md) and exports the imagesets.</div>",
           '<p class="toc">' + "".join(f'<a href="#{s}">{s}</a>' for s in groups["A"]["subgroups"]) + "</p>"]
    for sub, title in groups["A"]["subgroups"].items():
        rows = [a for a in a_assets if a["subgroup"] == sub]
        got = [a for a in rows if a["id"] in res_by_id]
        out.append(f'<h2 id="{sub}">{sub} {html.escape(title)} <small>{len(got)} of {len(rows)} delivered</small></h2>')
        miss = [a["id"] for a in rows if a["id"] not in res_by_id]
        if miss:
            out.append('<p class="missing">Not delivered yet: ' + ", ".join(f"<code>{i}</code>" for i in miss) + "</p>")
        for a in got:
            r = res_by_id[a["id"]]
            src = "../" + r["rel"].split("/", 2)[2]  # design/art/<folder>/<file> -> ../<folder>/<file>
            verdict = ('<div class="ok">intake: pass</div>' if not r["problems"] else
                       "".join(f'<div class="problem">intake: {html.escape(p)}</div>' for p in r["problems"]))
            base = "".join(_img(src, pt) for pt in PREVIEW_PT)
            card = "".join(_img(src, pt) for pt in PREVIEW_PT)
            if sub == "A1":
                base += _img(src, 120, "circle")
                card += _img(src, 120, "circle")
            out.append(
                '<div class="asset"><div class="meta">'
                f"<div><code>{a['id']}</code></div><div>{html.escape(a['accessibility_label'])}</div>"
                f'<div><span class="status {a["status"]}">{a["status"]}</span> '
                f'<span class="muted">{a["kind"]}, shown at {a["display_size"]} pt</span></div>'
                f"{verdict}</div>"
                f'<div class="strips"><div class="strip base">{base}</div><div class="strip card">{card}</div></div>'
                "</div>")
        checks = GENERAL_CHECKS + SUBGROUP_CHECKS.get(sub, [])
        ids = ", ".join(a["id"] for a in rows)
        out.append('<div class="checklist"><b>Owner checklist for ' + sub + "</b><ul>"
                   + "".join(f"<li><label><input type=\"checkbox\"> {html.escape(c)}</label></li>" for c in checks)
                   + "</ul><p class=\"muted\">To approve, send in chat (all "
                   f"{len(rows)} assets of {sub} must be delivered and pass intake):<br>"
                   f"<code>I approve {sub} ({len(rows)}): {html.escape(ids)} | name: &lt;your name&gt; | "
                   "date: YYYY-MM-DD</code></p></div>")
    others = [r for r in found["results"] if r["asset"]["group"] != "A"]
    if others or found["unknown"]:
        out.append("<h2>Other files <small>not part of the group A review</small></h2><ul>")
        out += [f"<li><code>{html.escape(r['rel'])}</code> (group {r['asset']['group']}, not shown)</li>" for r in others]
        out += [f'<li class="problem"><code>{html.escape(rel)}</code>: {html.escape(why)}</li>'
                for rel, why in found["unknown"]]
        out.append("</ul>")
    out += ["</main>", "</body>", "</html>"]
    return "\n".join(out) + "\n"


def write_review(root: str, m: dict, found: dict) -> str:
    path = os.path.join(root, REVIEW)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    vm.write_text(path, render_review(m, found))
    return path


# ------------------------------------------------------------------------- main
def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.abspath(os.path.join(HERE, "..", "..")))
    ap.add_argument("--mark", action="store_true",
                    help="move passing not-started / concept-only assets to master-received (never further)")
    ap.add_argument("--strict", action="store_true", help="also fail while any group A master is missing")
    ap.add_argument("--no-review", action="store_true", help="do not write design/art/review/index.html")
    ap.add_argument("--today", default=None, help=argparse.SUPPRESS)
    args = ap.parse_args(argv)
    root = args.root
    today = args.today or datetime.date.today().isoformat()

    try:
        m = load_manifest(root)
    except (OSError, ValueError) as e:
        print(f"ERROR: cannot load {vm.MANIFEST} ({e})", file=sys.stderr)
        return 2
    found = scan(root, m)
    failed = [r for r in found["results"] if r["problems"]]
    for r in found["results"]:
        if r["problems"]:
            for p in r["problems"]:
                print(f"FAIL {r['rel']}: {p}")
        else:
            print(f"ok   {r['rel']} ({r['asset']['status']})")
    for rel, why in found["unknown"]:
        print(f"UNKNOWN {rel}: {why}")
    for msg in found["inconsistent"]:
        print(f"INCONSISTENT {msg}")
    print(f"intake: {len(found['results'])} files, {len(found['results']) - len(failed)} pass, {len(failed)} fail, "
          f"{len(found['unknown'])} unknown; group A missing {len(found['missing'])} of "
          f"{sum(a['group'] == 'A' for a in m['assets'])}")

    status = 1 if (failed or found["unknown"] or found["inconsistent"]) else 0
    if args.strict and found["missing"]:
        print("missing (strict): " + ", ".join(found["missing"]))
        status = 1

    if args.mark:
        marked, refreshed, errors = mark(root, m, found, today)
        if errors:
            for e in errors:
                print(f"ERROR: {e}", file=sys.stderr)
            print("intake --mark: rolled back, nothing changed", file=sys.stderr)
            return 1
        print(f"intake --mark: {len(marked)} moved to {RECEIVED}" + (f": {', '.join(marked)}" if marked else ""))
        if refreshed:
            print(f"intake --mark: new file recorded for {len(refreshed)} {RECEIVED} assets (re-review): "
                  + ", ".join(refreshed))
        m = load_manifest(root)
        found = scan(root, m)

    if not args.no_review:
        path = write_review(root, m, found)
        print(f"review sheet: {os.path.relpath(path, root)}")
    return status


if __name__ == "__main__":
    sys.exit(main())
