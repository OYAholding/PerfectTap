#!/usr/bin/env python3
"""Tests for scripts/art/intake.py (stdlib unittest; temporary repository copies only).

    python3 -m unittest scripts/art/test_intake.py
"""
from __future__ import annotations

import contextlib
import io
import json
import os
import shutil
import struct
import sys
import tempfile
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
import intake  # noqa: E402
import validate_manifest as vm  # noqa: E402

GOOD_SVG = ('<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">'
            '<circle cx="32" cy="32" r="20" fill="#FABA42"/></svg>\n')


def png_bytes(w: int, h: int) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + b"\x00" * (w * 4) for _ in range(h))
    return (intake.PNG_SIG + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def svg(body: str, attrs: str = 'viewBox="0 0 64 64"', extra_ns: str = "") -> str:
    return f'<svg xmlns="http://www.w3.org/2000/svg"{extra_ns} {attrs}>{body}</svg>'


class Fixture:
    """Temporary copy of docs/art + ios/PerfectTap with empty design/art drop folders."""

    def __init__(self) -> None:
        self.root = tempfile.mkdtemp(prefix="art-intake-test-")
        shutil.copytree(os.path.join(ROOT, "docs/art"), self.path("docs/art"))
        shutil.copytree(os.path.join(ROOT, vm.APP), self.path(vm.APP),
                        ignore=shutil.ignore_patterns("*.xcodeproj", "build", "DerivedData", "*.png", "*.pdf"))
        shutil.copytree(os.path.join(ROOT, "scripts/art"), self.path("scripts/art"),
                        ignore=shutil.ignore_patterns("__pycache__"))
        for d in (intake.MASTERS, intake.VECTORS):
            os.makedirs(self.path(d))
            open(os.path.join(self.path(d), ".gitkeep"), "w").close()
        self.reset_statuses()

    def reset_statuses(self) -> None:
        """Start every case from a clean baseline (all not-started, no provenance), whatever
        the real repository's statuses are, because the drop folders start empty."""
        shutil.rmtree(self.path(os.path.join(vm.XCASSETS, "Art", "A")), ignore_errors=True)  # exported approved art
        m = self.manifest()
        swift = self.read(vm.CATALOG_SWIFT)
        for a in m["assets"]:
            a["status"], a["provenance"] = "not-started", {}
            swift = intake.set_swift_status(swift, a["id"], "not-started")
        vm.write_text(self.path(vm.MANIFEST), intake.manifest_text(m))
        vm.write_text(self.path(vm.CATALOG_SWIFT), swift)
        errors, _ = vm.validate(self.root, write_md=True)
        assert not errors, errors

    def path(self, rel: str) -> str:
        return os.path.join(self.root, rel)

    def write(self, rel: str, data) -> None:
        os.makedirs(os.path.dirname(self.path(rel)), exist_ok=True)
        with open(self.path(rel), "wb" if isinstance(data, bytes) else "w") as f:
            f.write(data)

    def read(self, rel: str) -> str:
        return vm.read_text(self.path(rel))

    def manifest(self) -> dict:
        return json.loads(self.read(vm.MANIFEST))

    def asset(self, aid: str) -> dict:
        return next(a for a in self.manifest()["assets"] if a["id"] == aid)

    def run(self, *args: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = intake.main(["--root", self.root, "--today", "2026-12-10", *args])
        return code, out.getvalue()

    def cleanup(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


class PngTests(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.mkdtemp(prefix="art-png-")

    def tearDown(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)

    def put(self, name: str, data: bytes) -> str:
        p = os.path.join(self.dir, name)
        with open(p, "wb") as f:
            f.write(data)
        return p

    def test_1024_png_passes(self) -> None:
        p = self.put("a.png", png_bytes(1024, 1024))
        self.assertEqual(intake.png_size(p), (1024, 1024))
        self.assertEqual(intake.check_png(p), [])

    def test_wrong_size_fails(self) -> None:
        for w, h in ((512, 512), (1024, 1023), (2048, 2048)):
            problems = intake.check_png(self.put(f"{w}x{h}.png", png_bytes(w, h)))
            self.assertTrue(problems and f"got {w}x{h}" in problems[0], problems)

    def test_not_a_png_fails(self) -> None:
        self.assertIn("not a PNG", intake.check_png(self.put("x.png", b"\xff\xd8\xff\xe0JFIF" + b"0" * 40))[0])
        self.assertIn("not a PNG", intake.check_png(self.put("y.png", b""))[0])

    def test_sips_agrees_when_available(self) -> None:
        if not shutil.which("sips"):
            self.skipTest("sips not available")
        import subprocess
        p = self.put("s.png", png_bytes(1024, 1024))
        out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", p], capture_output=True, text=True).stdout
        self.assertIn("pixelWidth: 1024", out)
        self.assertIn("pixelHeight: 1024", out)


class SvgTests(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.mkdtemp(prefix="art-svg-")

    def tearDown(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)

    def check(self, text: str) -> list[str]:
        p = os.path.join(self.dir, "x.svg")
        with open(p, "w", encoding="utf-8") as f:
            f.write(text)
        return intake.check_svg(p)

    def assertRejected(self, text: str, needle: str) -> None:
        problems = self.check(text)
        self.assertTrue(any(needle in p for p in problems), f"{needle!r} not in {problems}")

    def test_good_svg_passes(self) -> None:
        self.assertEqual(self.check(GOOD_SVG), [])
        local_ref = svg('<defs><path id="a" d="M0 0L1 1"/></defs><use href="#a"/>'
                        '<rect width="4" height="4" fill="url(#g)"/>')
        self.assertEqual(self.check(local_ref), [])

    def test_forbidden_elements(self) -> None:
        for tag in ("text", "image", "script", "foreignObject"):
            self.assertRejected(svg(f"<{tag}>x</{tag}>"), f"<{tag}>")
        self.assertRejected(svg('<g><text x="1">A<tspan>b</tspan></text></g>'), "<tspan>")

    def test_external_references(self) -> None:
        xlink = ' xmlns:xlink="http://www.w3.org/1999/xlink"'
        self.assertRejected(svg('<use href="https://example.com/a.svg#x"/>'), "external href")
        self.assertRejected(svg('<use xlink:href="other.svg#x"/>', extra_ns=xlink), "external href")
        self.assertRejected(svg('<rect width="1" height="1" fill="url(https://example.com/p)"/>'), "url(")
        self.assertRejected(svg('<rect width="1" height="1" style="fill:url(other.svg#g)"/>'), "url(")
        self.assertRejected(svg('<style>@import url(x.css);</style>'), "<style>")
        self.assertRejected(svg('<a href="javascript:alert(1)"><path d="M0 0"/></a>'), "external href")
        self.assertRejected(svg('<path d="M0 0" filter="data:x"/>'), "data:")

    def test_event_attributes(self) -> None:
        self.assertRejected(svg('<path d="M0 0" onclick="x()"/>'), "event attribute")
        self.assertRejected(svg("", attrs='viewBox="0 0 64 64" onload="x()"'), "event attribute")

    def test_viewbox(self) -> None:
        self.assertRejected(svg("<path d='M0 0'/>", attrs='width="64" height="64"'), "viewBox")
        self.assertRejected(svg("", attrs='viewBox="0 0 0 64"'), "viewBox")
        self.assertRejected(svg("", attrs='viewBox="0 0 64 32"'), "square")
        self.assertRejected(svg("", attrs='viewBox="a b c d"'), "viewBox")

    def test_structure(self) -> None:
        self.assertRejected('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><g></svg>', "well-formed")
        self.assertRejected("not xml at all", "well-formed")
        self.assertRejected('<!DOCTYPE svg [<!ENTITY x "y">]>' + svg("&x;"), "DOCTYPE")
        self.assertRejected('<svg viewBox="0 0 64 64"/>', "SVG namespace")
        self.assertRejected('<html xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"/>', "root element")

    def test_size_limit(self) -> None:
        self.assertRejected(svg("<!--" + "x" * (intake.MAX_SVG_BYTES + 10) + "-->"), "larger than")


class FallbackParserTests(unittest.TestCase):
    """The stdlib-only parser used when pyexpat cannot load must be strict too."""

    def parse(self, text: str):
        return intake.parse_xml_fallback(text.encode("utf-8"))

    def test_parses_namespaces_like_elementtree(self) -> None:
        root = self.parse('<?xml version="1.0"?><!-- c -->' + svg(
            '<g><use xlink:href="#a"/></g>', extra_ns=' xmlns:xlink="http://www.w3.org/1999/xlink"'))
        self.assertEqual(root.tag, "{http://www.w3.org/2000/svg}svg")
        self.assertEqual(root.get("viewBox"), "0 0 64 64")
        use = [e for e in root.iter() if e.tag.endswith("}use")][0]
        self.assertEqual(use.get("{http://www.w3.org/1999/xlink}href"), "#a")

    def test_rejects_malformed(self) -> None:
        bad = [
            "<svg><g></svg>",
            "<svg></g>",
            "<svg>",
            "<a/><b/>",
            "text<svg/>",
            '<svg a="1" a="2"/>',
            "<svg><p:x/></svg>",
            "<svg>&nbsp;</svg>",
            "<svg>a < b</svg>",
            '<!DOCTYPE svg><svg/>',
            "",
            "<svg a=1/>",
        ]
        for text in bad:
            with self.subTest(text=text), self.assertRaises(ValueError):
                self.parse(text)

    def test_repository_svgs_parse_identically(self) -> None:
        folder = os.path.join(ROOT, intake.VECTORS)
        for name in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
            if name.endswith(".svg"):
                with open(os.path.join(folder, name), "rb") as fh:
                    data = fh.read()
                tags = [e.tag for e in intake.parse_xml_fallback(data).iter()]
                try:
                    import xml.etree.ElementTree as ET
                    expected = [e.tag for e in ET.fromstring(data).iter()]
                except ImportError:
                    continue
                self.assertEqual(tags, expected, name)


class ScanTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()

    def tearDown(self) -> None:
        self.fx.cleanup()

    def test_empty_drop_folders_report_all_group_a_missing(self) -> None:
        found = intake.scan(self.fx.root, self.fx.manifest())
        self.assertEqual(found["results"], [])
        self.assertEqual(len(found["missing"]), 89)
        code, out = self.fx.run("--no-review")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.fx.run("--no-review", "--strict")[0], 1)

    def test_unknown_and_misplaced_files(self) -> None:
        self.fx.write(f"{intake.VECTORS}/mode_classics.svg", GOOD_SVG)       # typo: not an id
        self.fx.write(f"{intake.MASTERS}/coin_single.jpg", b"x")             # wrong type
        self.fx.write(f"{intake.VECTORS}/coin_single.svg", GOOD_SVG)         # raster id as SVG
        self.fx.write(f"{intake.MASTERS}/mode_zen.png", png_bytes(1024, 1024))  # vector id as PNG
        found = intake.scan(self.fx.root, self.fx.manifest())
        unknown = dict(found["unknown"])
        self.assertIn(f"{intake.VECTORS}/mode_classics.svg", unknown)
        self.assertIn(f"{intake.MASTERS}/coin_single.jpg", unknown)
        bad = {r["id"]: r["problems"] for r in found["results"]}
        self.assertIn("raster asset", bad["coin_single"][0])
        self.assertIn("vector asset", bad["mode_zen"][0])
        code, out = self.fx.run("--no-review")
        self.assertEqual(code, 1)
        self.assertIn("UNKNOWN", out)

    def test_repository_vector_candidates_pass_and_match_manifest(self) -> None:
        folder = os.path.join(ROOT, intake.VECTORS)
        ids = sorted(n[:-4] for n in os.listdir(folder) if n.endswith(".svg"))
        if not ids:
            self.skipTest("no vector candidates in the repository")
        m = json.loads(vm.read_text(os.path.join(ROOT, vm.MANIFEST)))
        wanted = sorted(a["id"] for a in m["assets"] if a["group"] == "A" and a["kind"] == "vector")
        self.assertEqual(ids, wanted)
        for aid in ids:
            self.assertEqual(intake.check_svg(os.path.join(folder, aid + ".svg")), [], aid)


class MarkTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()

    def tearDown(self) -> None:
        self.fx.cleanup()

    def test_mark_moves_passing_assets_to_master_received_only(self) -> None:
        self.fx.write(f"{intake.VECTORS}/mode_classic.svg", GOOD_SVG)
        self.fx.write(f"{intake.MASTERS}/coin_single.png", png_bytes(1024, 1024))
        self.fx.write(f"{intake.MASTERS}/coin_stack.png", png_bytes(512, 512))  # fails intake
        code, out = self.fx.run("--mark")
        self.assertEqual(code, 1, out)  # one delivered file fails
        self.assertEqual(self.fx.asset("mode_classic")["status"], "master-received")
        self.assertEqual(self.fx.asset("coin_single")["status"], "master-received")
        self.assertEqual(self.fx.asset("coin_stack")["status"], "not-started")
        prov = self.fx.asset("coin_single")["provenance"]
        self.assertEqual(prov["master_file"], "design/art/masters/coin_single.png")
        self.assertEqual(prov["master_sha256"], intake.sha256(self.fx.path("design/art/masters/coin_single.png")))
        self.assertEqual(prov["received_on"], "2026-12-10")
        self.assertNotIn("approved_by", prov)
        swift = self.fx.read(vm.CATALOG_SWIFT)
        self.assertIn('ArtEntry(.modeClassic, .a, "A10", .vector, .masterReceived, "Classic mode")', swift)
        self.assertIn("ArtEntry(.coinStack, .a, \"A2\", .raster, .notStarted", swift)
        self.assertNotIn(".approved,", swift)
        errors, counts = vm.validate(self.fx.root)
        self.assertEqual(errors, [])
        self.assertEqual(counts["approved"], 0)
        self.assertIn("| `mode_classic` | vector | master-received |", self.fx.read(vm.MANIFEST_MD))

    def test_mark_is_idempotent_and_never_goes_further(self) -> None:
        self.fx.write(f"{intake.VECTORS}/mode_classic.svg", GOOD_SVG)
        self.assertEqual(self.fx.run("--mark")[0], 0)
        before = self.fx.read(vm.MANIFEST)
        self.assertEqual(self.fx.run("--mark")[0], 0)
        self.assertEqual(self.fx.read(vm.MANIFEST), before)
        statuses = {a["status"] for a in self.fx.manifest()["assets"]}
        self.assertTrue(statuses <= {"not-started", "master-received"})

    def test_concept_only_is_marked_and_new_file_is_recorded(self) -> None:
        m = self.fx.manifest()
        next(a for a in m["assets"] if a["id"] == "mode_zen")["status"] = "concept-only"
        vm.write_text(self.fx.path(vm.MANIFEST), intake.manifest_text(m))
        vm.write_text(self.fx.path(vm.CATALOG_SWIFT),
                      intake.set_swift_status(self.fx.read(vm.CATALOG_SWIFT), "mode_zen", "concept-only"))
        vm.validate(self.fx.root, write_md=True)
        self.fx.write(f"{intake.VECTORS}/mode_zen.svg", GOOD_SVG)
        self.assertEqual(self.fx.run("--mark")[0], 0)
        first = self.fx.asset("mode_zen")["provenance"]["master_sha256"]
        self.assertEqual(self.fx.asset("mode_zen")["status"], "master-received")
        self.fx.write(f"{intake.VECTORS}/mode_zen.svg", GOOD_SVG.replace("r=\"20\"", "r=\"21\""))
        code, out = self.fx.run("--mark")
        self.assertEqual(code, 0, out)
        self.assertIn("re-review", out)
        self.assertNotEqual(self.fx.asset("mode_zen")["provenance"]["master_sha256"], first)
        self.assertEqual(self.fx.asset("mode_zen")["status"], "master-received")

    def test_mark_rolls_back_when_swift_cannot_follow(self) -> None:
        self.fx.write(f"{intake.VECTORS}/mode_classic.svg", GOOD_SVG)
        swift = self.fx.read(vm.CATALOG_SWIFT).replace(
            'ArtEntry(.modeClassic, .a, "A10", .vector, .notStarted, "Classic mode"),', "")
        vm.write_text(self.fx.path(vm.CATALOG_SWIFT), swift)
        manifest_before = self.fx.read(vm.MANIFEST)
        code, out = self.fx.run("--mark")
        self.assertEqual(code, 1)
        self.assertIn("rolled back", out)
        self.assertEqual(self.fx.read(vm.MANIFEST), manifest_before)
        self.assertEqual(self.fx.read(vm.CATALOG_SWIFT), swift)

    def test_status_without_valid_file_is_inconsistent(self) -> None:
        self.fx.write(f"{intake.VECTORS}/mode_classic.svg", GOOD_SVG)
        self.assertEqual(self.fx.run("--mark")[0], 0)
        os.remove(self.fx.path(f"{intake.VECTORS}/mode_classic.svg"))
        code, out = self.fx.run("--no-review")
        self.assertEqual(code, 1)
        self.assertIn("INCONSISTENT mode_classic", out)
        self.assertEqual(self.fx.asset("mode_classic")["status"], "master-received")  # never downgraded

    def test_set_swift_status_requires_one_row(self) -> None:
        with self.assertRaises(ValueError):
            intake.set_swift_status("no rows here", "mode_classic", "master-received")


class ReviewSheetTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()

    def tearDown(self) -> None:
        self.fx.cleanup()

    def test_review_sheet_is_self_contained(self) -> None:
        self.fx.write(f"{intake.VECTORS}/mode_classic.svg", GOOD_SVG)
        self.fx.write(f"{intake.MASTERS}/avatar_king.png", png_bytes(1024, 1024))
        self.fx.write(f"{intake.MASTERS}/avatar_knight.png", png_bytes(1024, 1024))  # group B
        self.assertEqual(self.fx.run("--mark")[0], 0)
        page = self.fx.read(intake.REVIEW)
        self.assertTrue(page.startswith("<!DOCTYPE html>"))
        for sub in ("A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9", "A10", "A11", "A12"):
            self.assertIn(f'<h2 id="{sub}">', page)
            self.assertIn(f"Owner checklist for {sub}", page)
        self.assertIn('src="../vector/mode_classic.svg"', page)
        self.assertIn('src="../masters/avatar_king.png"', page)
        self.assertNotIn('src="../masters/avatar_knight.png"', page)  # group B is never shown
        for pt in intake.PREVIEW_PT:
            self.assertIn(f'width="{pt}" height="{pt}"', page)
        self.assertIn(intake.BG_BASE, page)
        self.assertIn(intake.BG_CARD, page)
        self.assertIn("Classic mode", page)
        self.assertIn("master-received", page)
        self.assertIn("not an approval", page)
        self.assertIn("O4", page)
        low = page.lower()
        for banned in ("<script", "http://", "https://", "fetch(", "xmlhttprequest", "@import"):
            self.assertNotIn(banned, low)


if __name__ == "__main__":
    unittest.main()
