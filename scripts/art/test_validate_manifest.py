#!/usr/bin/env python3
"""Regression tests for the version-aware art release gate (scripts/art/validate_manifest.py).

Python 3 standard library only (unittest). Every case runs on a temporary copy of
docs/art + ios/PerfectTap; the real manifest and its statuses are never modified.

    python3 scripts/art/test_validate_manifest.py [-v]

Policy under test (docs/art/CI_GATE.md): an asset is release-required when the app's
MARKETING_VERSION (ios/PerfectTap/project.yml) >= its required_from_version (group
default, optional per-asset override). Missing or malformed configuration fails closed.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
import intake  # noqa: E402
import validate_manifest as vm  # noqa: E402

PROV = {"approved_by": "fixture", "approved_on": "2026-01-01"}


class Fixture:
    """Temporary repository copy with helpers to mutate it."""

    def __init__(self) -> None:
        self.root = tempfile.mkdtemp(prefix="art-gate-test-")
        shutil.copytree(os.path.join(ROOT, "docs/art"), os.path.join(self.root, "docs/art"))
        shutil.copytree(os.path.join(ROOT, vm.APP), os.path.join(self.root, vm.APP),
                        ignore=shutil.ignore_patterns("*.xcodeproj", "build", "DerivedData", "*.png", "*.pdf"))
        self.reset_approvals()

    def reset_approvals(self) -> None:
        """Every case starts with all group A art delivered but unapproved, whatever the
        owner has approved in the real repository since."""
        shutil.rmtree(self.path(os.path.join(vm.XCASSETS, "Art", "A")), ignore_errors=True)
        m = self.manifest()
        swift = self.read(vm.CATALOG_SWIFT)
        for a in m["assets"]:
            if a["status"] in ("approved", "active"):
                a["status"] = "master-received"
                for key in ("approved_by", "approved_on", "approval_message"):
                    a["provenance"].pop(key, None)
                swift = intake.set_swift_status(swift, a["id"], "master-received")
        self.write(vm.CATALOG_SWIFT, swift)
        self.save_manifest(m)

    def path(self, rel: str) -> str:
        return os.path.join(self.root, rel)

    def read(self, rel: str) -> str:
        return vm.read_text(self.path(rel))

    def write(self, rel: str, text: str) -> None:
        os.makedirs(os.path.dirname(self.path(rel)), exist_ok=True)
        vm.write_text(self.path(rel), text)

    # -- project.yml
    def set_version(self, version: str) -> None:
        src, n = re.subn(r'MARKETING_VERSION:\s*"[^"]*"', f'MARKETING_VERSION: "{version}"', self.read(vm.PROJECT_YML))
        assert n == 1
        self.write(vm.PROJECT_YML, src)

    def edit_project(self, fn) -> None:
        self.write(vm.PROJECT_YML, fn(self.read(vm.PROJECT_YML)))

    # -- manifest
    def manifest(self) -> dict:
        return json.loads(self.read(vm.MANIFEST))

    def save_manifest(self, m: dict, regenerate_md: bool = True) -> None:
        self.write(vm.MANIFEST, json.dumps(m, ensure_ascii=False, indent=2) + "\n")
        if regenerate_md:
            try:
                self.write(vm.MANIFEST_MD, vm.render_md(m))
            except (KeyError, TypeError, AttributeError):
                pass  # malformed fixture: the validator must report it

    def approve(self, predicate) -> None:
        """Approve (with provenance) every asset matching predicate, in the manifest AND the Swift mirror."""
        m = self.manifest()
        ids = []
        for a in m["assets"]:
            if predicate(a):
                a["status"], a["provenance"] = "approved", dict(PROV)
                ids.append(a["id"])
        self.save_manifest(m)
        swift = self.read(vm.CATALOG_SWIFT)
        for aid in ids:
            swift, n = re.subn(r"(ArtEntry\(\." + vm.camel(aid) + r",[^)]*?)\.\w+(, \"[^\"]*\"\))",
                               r"\1.approved\2", swift, count=1)
            assert n == 1, aid
        self.write(vm.CATALOG_SWIFT, swift)

    def view(self, code: str) -> None:
        self.write(os.path.join(vm.APP, "Views/GateFixtureView.swift"), code)

    def run(self, release: bool):
        return vm.validate(self.root, release=release)

    def cleanup(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


class GateTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()
        self.addCleanup(self.fx.cleanup)

    def assertPasses(self, release: bool) -> dict:
        errors, counts = self.fx.run(release)
        self.assertEqual(errors, [], f"expected pass (release={release})")
        return counts

    def assertFails(self, release: bool, needle: str) -> list[str]:
        errors, _ = self.fx.run(release)
        self.assertTrue(errors, f"expected failure (release={release})")
        self.assertTrue(any(needle in e for e in errors), f"no error containing {needle!r}: {errors[:5]}")
        return errors


class VersionMatrix(GateTestCase):
    def test_hotfix_1_2_0_passes_with_unapproved_1_2_1_assets(self):
        for v in ("1.2.0", "1.2.0.1", "1.2.0.9", "1.1.9"):
            with self.subTest(version=v):
                self.fx.set_version(v)
                counts = self.assertPasses(release=True)
                self.assertEqual(counts["required"], 0)

    def test_hotfix_1_2_0_with_gated_reference_passes(self):
        self.fx.set_version("1.2.0.1")
        self.fx.view("let v = ArtImage(.trophySilver, size: 1) { EmptyView() }\n")
        self.assertPasses(release=True)

    def test_1_2_1_fails_while_any_group_a_unapproved(self):
        self.fx.set_version("1.2.1")
        self.assertFails(release=True, needle="89 assets release-required at app version 1.2.1 are not approved")

    def test_1_2_1_fails_with_exactly_one_unapproved(self):
        self.fx.set_version("1.2.1")
        self.fx.approve(lambda a: a["group"] == "A" and a["id"] != "trophy_gold")
        errors = self.assertFails(release=True, needle="1 assets release-required at app version 1.2.1")
        self.assertTrue(any("trophy_gold" in e for e in errors))

    def test_1_2_1_names_gated_reference_to_unapproved_required_asset(self):
        self.fx.set_version("1.2.1")
        self.fx.view("let v = ArtImage(.trophySilver, size: 1) { EmptyView() }\n")
        self.assertFails(release=True, needle="trophy_silver (status master-received) is referenced as display art")

    def test_1_2_1_passes_when_all_group_a_approved(self):
        self.fx.set_version("1.2.1")
        self.fx.approve(lambda a: a["group"] == "A")
        counts = self.assertPasses(release=True)
        self.assertEqual((counts["required"], counts["required_pending"]), (89, 0))

    def test_future_versions_inherit_requirements(self):
        for v in ("1.2.2", "1.3", "2.0.0"):
            with self.subTest(version=v):
                self.fx.set_version(v)
                self.assertFails(release=True, needle="release-required at app version")
        self.fx.approve(lambda a: a["group"] == "A")
        for v in ("1.2.2", "1.3", "2.0.0"):
            with self.subTest(version=v, approved=True):
                self.fx.set_version(v)
                self.assertPasses(release=True)

    def test_per_asset_override_adds_requirement_from_later_version(self):
        m = self.fx.manifest()
        for a in m["assets"]:
            if a["id"] == "cos_paw_button":
                a["required_from_version"] = "1.2.2"
        self.fx.save_manifest(m)
        self.fx.approve(lambda a: a["group"] == "A")
        self.fx.set_version("1.2.1")
        self.assertPasses(release=True)
        self.fx.set_version("1.2.2")
        self.assertFails(release=True, needle="cos_paw_button")

    def test_cli_exit_codes(self):
        script = os.path.join(HERE, "validate_manifest.py")
        self.fx.set_version("1.2.0.1")
        ok = subprocess.run([sys.executable, script, "--root", self.fx.root, "--release"], capture_output=True)
        self.assertEqual(ok.returncode, 0, ok.stderr.decode())
        self.fx.set_version("1.2.1")
        bad = subprocess.run([sys.executable, script, "--root", self.fx.root, "--release"], capture_output=True)
        self.assertEqual(bad.returncode, 1)
        self.assertIn(b"release-required at app version 1.2.1", bad.stderr)


class FailClosed(GateTestCase):
    """Missing or malformed release configuration must fail in BOTH modes."""

    def assertFailsBoth(self, needle: str) -> None:
        self.assertFails(release=False, needle=needle)
        self.assertFails(release=True, needle=needle)

    def test_no_marketing_version(self):
        self.fx.edit_project(lambda s: re.sub(r"^\s*MARKETING_VERSION:.*\n", "", s, flags=re.M))
        self.assertFailsBoth("no MARKETING_VERSION")
        self.assertFails(release=True, needle="app version unknown")

    def test_missing_project_yml(self):
        os.remove(self.fx.path(vm.PROJECT_YML))
        self.assertFailsBoth("cannot read app version")

    def test_unparsable_versions(self):
        for v in ("1.2.x", "$(APP_VERSION)", "v1.2.1", "", "1.2.1-beta", "1..2", "01.2.1", "1.2.1.0.0"):
            with self.subTest(version=v):
                self.fx.set_version(v)
                self.assertFailsBoth("MARKETING_VERSION")

    def test_conflicting_marketing_versions(self):
        self.fx.edit_project(lambda s: re.sub(r'MARKETING_VERSION: "([^"]+)"',
                                                r'MARKETING_VERSION: "\1"\n        MARKETING_VERSION: "\1.9"', s, count=1))
        self.assertFailsBoth("several MARKETING_VERSION values")

    def test_short_version_not_from_marketing_version(self):
        self.fx.edit_project(lambda s: s.replace("CFBundleShortVersionString: $(MARKETING_VERSION)",
                                                 "CFBundleShortVersionString: 1.2.1", 1))
        self.assertFailsBoth("CFBundleShortVersionString must be $(MARKETING_VERSION)")

    def _mutate_manifest(self, fn) -> None:
        m = self.fx.manifest()
        fn(m)
        self.fx.save_manifest(m)

    def test_group_missing_required_from_version(self):
        self._mutate_manifest(lambda m: m["groups"]["A"].pop("required_from_version"))
        self.assertFailsBoth("group A has no 'required_from_version'")

    def test_group_invalid_required_from_version(self):
        for bad in ("next", "1.2.1-rc", 121, True, ["1.2.1"], ""):
            with self.subTest(value=bad):
                self._mutate_manifest(lambda m: m["groups"]["A"].__setitem__("required_from_version", bad))
                self.assertFailsBoth("group A required_from_version")

    def test_group_a_null_does_not_silently_pass_release_at_1_2_1(self):
        # Removing the requirement is a visible manifest change (diff + regenerated MD), never a silent bypass;
        # the real-manifest pin below catches it in CI.
        self._mutate_manifest(lambda m: m["groups"]["A"].__setitem__("required_from_version", None))
        self.fx.set_version("1.2.1")
        self.assertPasses(release=True)
        self.assertNotEqual(self.fx.read(vm.MANIFEST_MD), vm.read_text(os.path.join(ROOT, vm.MANIFEST_MD)))

    def test_group_b_must_never_be_required(self):
        self._mutate_manifest(lambda m: m["groups"]["B"].__setitem__("required_from_version", "1.2.1"))
        self.assertFailsBoth("group B is never displayed")

    def test_asset_override_invalid(self):
        def fn(m):
            next(a for a in m["assets"] if a["id"] == "trophy_gold")["required_from_version"] = "soon"
        self._mutate_manifest(fn)
        self.assertFailsBoth("trophy_gold required_from_version 'soon'")

    def test_asset_override_on_group_b(self):
        def fn(m):
            next(a for a in m["assets"] if a["group"] == "B")["required_from_version"] = "1.2.1"
        self._mutate_manifest(fn)
        self.assertFailsBoth("is group B (never displayed)")

    def test_unknown_group_declared(self):
        self._mutate_manifest(lambda m: m["groups"].__setitem__("D", {"description": "x", "expected_count": 0,
                                                                     "required_from_version": None,
                                                                     "subgroups": {"D1": "x"}}))
        self.assertFailsBoth("unknown group 'D'")

    def test_asset_with_unknown_group(self):
        def fn(m):
            next(a for a in m["assets"] if a["id"] == "trophy_gold")["group"] = "Z"
        self._mutate_manifest(fn)
        self.assertFailsBoth("group must be one of A/B/C")

    def test_group_missing(self):
        self._mutate_manifest(lambda m: m["groups"].pop("C"))
        self.assertFailsBoth("group 'C' is not declared")

    def test_schema_version_unsupported(self):
        self._mutate_manifest(lambda m: m.__setitem__("schema_version", 1))
        self.assertFailsBoth("schema_version 1 is not supported")

    def test_manifest_not_json(self):
        self.fx.write(vm.MANIFEST, "{not json")
        self.assertFailsBoth("cannot load")

    def test_manifest_top_level_not_object(self):
        self.fx.write(vm.MANIFEST, "[]")
        self.assertFailsBoth("top level must be an object")


class ShipSafetyAtAnyVersion(GateTestCase):
    """Rules that hold whatever the version: B never in UI, no bypass, no unapproved imageset."""

    def test_group_b_in_ui_fails(self):
        for code in ('let a = "avatar_knight"\n', "let a = ArtID.avatarGhost\n"):
            for v in ("1.2.0.1", "1.2.1"):
                with self.subTest(code=code, version=v):
                    self.fx.set_version(v)
                    self.fx.view(code)
                    self.assertFails(release=False, needle="group B (inactive)")
                    self.assertFails(release=True, needle="group B (inactive)")

    def test_bypass_patterns_fail(self):
        cases = {
            'let v = Image("trophy_gold")\n': "bypasses the art gate",
            'let v = UIImage(named: "coin_single")\n': "bypasses the art gate",
            "let v = Image(ArtID.coinSingle.rawValue)\n": ".rawValue bypasses the art gate",
            "let v = Image(ArtCatalog.imageName(.trophyGold))\n": "ArtCatalog.imageName( bypasses",
        }
        self.fx.set_version("1.2.0.1")
        for code, needle in cases.items():
            with self.subTest(code=code):
                self.fx.view(code)
                self.assertFails(release=False, needle=needle)
                self.assertFails(release=True, needle=needle)

    def test_unapproved_imageset_fails_on_hotfix(self):
        self.fx.set_version("1.2.0.1")
        d = self.fx.path(os.path.join(vm.XCASSETS, "Art", "A", "trophy_gold.imageset"))
        os.makedirs(d)
        with open(os.path.join(d, "trophy_gold@3x.png"), "wb") as f:
            f.write(b"\x89PNG\r\n\x1a\n")
        self.assertFails(release=True, needle="wired for display")

    def test_unapproved_group_c_reference_fails_on_hotfix(self):
        self.fx.set_version("1.2.0.1")
        self.fx.view("let v = ArtImage(.cosPawButton, size: 1) { EmptyView() }\n")
        self.assertFails(release=True, needle="group C cos_paw_button")


class DefaultModeUnchanged(GateTestCase):
    def test_default_mode_ignores_release_requirements(self):
        for v in ("1.2.0", "1.2.1", "1.3.0"):
            with self.subTest(version=v):
                self.fx.set_version(v)
                self.fx.view("let v = ArtImage(.trophySilver, size: 1) { EmptyView() }\n")
                self.assertPasses(release=False)


class RealRepository(unittest.TestCase):
    def test_real_tree_default_mode_passes(self):
        errors, _ = vm.validate(ROOT)
        self.assertEqual(errors, [])

    def test_real_manifest_policy_is_pinned(self):
        m = json.loads(vm.read_text(os.path.join(ROOT, vm.MANIFEST)))
        self.assertEqual(m["groups"]["A"]["required_from_version"], "1.2.1",
                         "group A must stay release-required from 1.2.1 (owner policy, docs/art/CI_GATE.md)")
        self.assertIsNone(m["groups"]["B"]["required_from_version"])
        overrides = [a["id"] for a in m["assets"] if a["group"] == "A" and "required_from_version" in a]
        self.assertEqual(overrides, [], "group A assets must not override the group requirement")

    def test_real_tree_release_mode_matches_version(self):
        errors, counts = vm.validate(ROOT, release=True)
        version = vm.parse_version(counts["app_version"])
        self.assertIsNotNone(version)
        if version < (1, 2, 1, 0):
            self.assertEqual(errors, [])
        elif counts["required_pending"]:
            self.assertTrue(any(e.startswith("--release") for e in errors))


if __name__ == "__main__":
    unittest.main()
