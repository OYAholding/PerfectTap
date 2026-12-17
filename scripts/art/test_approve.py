#!/usr/bin/env python3
"""Tests for scripts/art/approve.py (stdlib unittest; temporary repository copies only).

The real manifest is never touched: every case approves fixture assets in a temp copy.

    python3 -m unittest scripts/art/test_approve.py
"""
from __future__ import annotations

import contextlib
import io
import os
import shutil
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import approve  # noqa: E402
import intake  # noqa: E402
import validate_manifest as vm  # noqa: E402
from test_intake import GOOD_SVG, Fixture, png_bytes  # noqa: E402

A12 = ("ach_frame_unlocked", "ach_frame_locked", "badge_h2h")
OWNER = ["--approver", "Test Owner", "--date", "2026-12-10", "--owner-message", "I approve A12"]


class ApproveTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()
        for aid in A12 + ("mode_classic",):
            self.fx.write(f"{intake.VECTORS}/{aid}.svg", GOOD_SVG)
        self.fx.write(f"{intake.MASTERS}/coin_single.png", png_bytes(1024, 1024))
        code, out = self.fx.run("--mark", "--no-review")
        assert code == 0, out
        self.snapshot = self.state()

    def tearDown(self) -> None:
        self.fx.cleanup()

    def state(self) -> dict:
        rels = (vm.MANIFEST, vm.CATALOG_SWIFT, vm.MANIFEST_MD, approve.PROVENANCE)
        art = self.fx.path(os.path.join(vm.XCASSETS, "Art"))
        tree = sorted(os.path.relpath(os.path.join(d, f), art) for d, _, fs in os.walk(art) for f in fs)
        return {**{r: self.fx.read(r) for r in rels}, "imagesets": tree}

    def approve(self, *args: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            try:
                code = approve.main(["--root", self.fx.root, *args])
            except SystemExit as e:  # argparse
                code = e.code
        return code, out.getvalue()

    def assertUnchanged(self) -> None:
        self.assertEqual(self.state(), self.snapshot)

    # -- refusals: nothing changes
    def test_requires_approver_date_and_owner_message(self) -> None:
        self.assertEqual(self.approve("--date", "2026-12-10", "--owner-message", "ok", "badge_h2h")[0], 2)
        self.assertEqual(self.approve("--approver", "Test Owner", "--owner-message", "ok", "badge_h2h")[0], 2)
        self.assertEqual(self.approve("--approver", "Test Owner", "--date", "2026-12-10", "badge_h2h")[0], 2)
        self.assertUnchanged()

    def test_rejects_bad_dates_and_non_owner_approvers(self) -> None:
        for date in ("2026-13-01", "10-12-2026", "2026-02-30", "today"):
            code, out = self.approve("--approver", "Test Owner", "--date", date, "--owner-message", "ok", "badge_h2h")
            self.assertEqual(code, 1, date)
            self.assertIn("REFUSED", out)
        for who in ("Claude", "art agent", "CI", "  ", "fixture"):
            code, _ = self.approve("--approver", who, "--date", "2026-12-10", "--owner-message", "ok", "badge_h2h")
            self.assertEqual(code, 1, who)
        self.assertEqual(self.approve("--approver", "Test Owner", "--date", "2026-12-10",
                                      "--owner-message", "   ", "badge_h2h")[0], 1)
        self.assertUnchanged()

    def test_requires_explicit_ids_or_subgroup(self) -> None:
        self.assertEqual(self.approve(*OWNER)[0], 1)
        self.assertEqual(self.approve(*OWNER, "--subgroup", "A99")[0], 1)
        self.assertEqual(self.approve(*OWNER, "no_such_asset")[0], 1)
        self.assertUnchanged()

    def test_refuses_assets_not_master_received(self) -> None:
        code, out = self.approve(*OWNER, "coin_stack")
        self.assertEqual(code, 1)
        self.assertIn("status is not-started", out)
        self.assertUnchanged()

    def test_refuses_incomplete_subgroup(self) -> None:
        code, out = self.approve(*OWNER, "--subgroup", "A10")  # only mode_classic delivered
        self.assertEqual(code, 1)
        self.assertIn("mode_endless: status is not-started", out)
        self.assertUnchanged()

    def test_refuses_group_b(self) -> None:
        self.fx.write(f"{intake.MASTERS}/avatar_knight.png", png_bytes(1024, 1024))
        self.assertEqual(self.fx.run("--mark", "--no-review")[0], 0)
        self.snapshot = self.state()
        code, out = self.approve(*OWNER, "avatar_knight")
        self.assertEqual(code, 1)
        self.assertIn("group B", out)
        self.assertUnchanged()

    def test_refuses_file_that_fails_intake_or_changed_since_intake(self) -> None:
        self.fx.write(f"{intake.VECTORS}/badge_h2h.svg", GOOD_SVG.replace("</svg>", "<text>H2H</text></svg>"))
        code, out = self.approve(*OWNER, "badge_h2h")
        self.assertEqual(code, 1)
        self.assertIn("<text> is not allowed", out)
        self.fx.write(f"{intake.VECTORS}/badge_h2h.svg", GOOD_SVG.replace('r="20"', 'r="19"'))
        code, out = self.approve(*OWNER, "badge_h2h")
        self.assertEqual(code, 1)
        self.assertIn("differs from the one intake recorded", out)

    def test_all_or_nothing(self) -> None:
        code, out = self.approve(*OWNER, "badge_h2h", "coin_stack")
        self.assertEqual(code, 1)
        self.assertUnchanged()

    def test_dry_run_changes_nothing(self) -> None:
        code, out = self.approve(*OWNER, "--subgroup", "A12", "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertIn("3 assets eligible", out)
        self.assertUnchanged()

    # -- success
    def test_approves_subgroup_consistently_without_export(self) -> None:
        code, out = self.approve(*OWNER, "--subgroup", "A12", "--no-export")
        self.assertEqual(code, 0, out)
        for aid in A12:
            a = self.fx.asset(aid)
            self.assertEqual(a["status"], "approved")
            self.assertEqual(a["provenance"]["approved_by"], "Test Owner")
            self.assertEqual(a["provenance"]["approved_on"], "2026-12-10")
            self.assertEqual(a["provenance"]["approval_message"], "I approve A12")
            self.assertIn(f"### {aid}\n", self.fx.read(approve.PROVENANCE))
            self.assertIn(f"ArtEntry(.{vm.camel(aid)}, .a, \"A12\", .vector, .approved,", self.fx.read(vm.CATALOG_SWIFT))
        prov = self.fx.read(approve.PROVENANCE)
        self.assertNotIn("_None yet._", prov)
        self.assertIn("- Approved by: Test Owner", prov)
        self.assertIn('- Owner approval message: "I approve A12"', prov)
        self.assertEqual(self.fx.asset("mode_classic")["status"], "master-received")
        errors, counts = vm.validate(self.fx.root)
        self.assertEqual(errors, [])
        self.assertEqual(counts["approved"], 3)
        self.assertIn("| `badge_h2h` | vector | approved |", self.fx.read(vm.MANIFEST_MD))
        # a second approval of the same assets is refused (already approved)
        self.assertEqual(self.approve(*OWNER, "badge_h2h", "--no-export")[0], 1)
        # intake never touches approved assets
        self.assertEqual(self.fx.run("--mark", "--no-review")[0], 0)
        self.assertEqual(self.fx.asset("badge_h2h")["status"], "approved")

    def test_intake_flags_an_approved_file_that_changed(self) -> None:
        self.assertEqual(self.approve(*OWNER, "badge_h2h", "--no-export")[0], 0)
        self.fx.write(f"{intake.VECTORS}/badge_h2h.svg", GOOD_SVG.replace('r="20"', 'r="18"'))
        code, out = self.fx.run("--mark", "--no-review")
        self.assertEqual(code, 1)
        self.assertIn("approved file changed after approval", out)
        self.assertEqual(self.fx.asset("badge_h2h")["status"], "approved")

    @unittest.skipUnless(shutil.which("sips"), "export.sh needs sips (macOS)")
    def test_approves_and_exports_raster_and_vector(self) -> None:
        code, out = self.approve(*OWNER, "coin_single", "mode_classic")
        self.assertEqual(code, 0, out)
        art = self.fx.path(os.path.join(vm.XCASSETS, "Art", "A"))
        self.assertTrue(os.path.isfile(os.path.join(art, "mode_classic.imageset", "mode_classic.svg")))
        self.assertTrue(os.path.isfile(os.path.join(art, "coin_single.imageset", "coin_single@3x.png")))
        self.assertEqual(vm.validate(self.fx.root)[0], [])

    def test_export_failure_rolls_everything_back(self) -> None:
        vm.write_text(self.fx.path(approve.EXPORT), "#!/usr/bin/env bash\necho boom >&2\nexit 1\n")
        code, out = self.approve(*OWNER, "badge_h2h")
        self.assertEqual(code, 1)
        self.assertIn("rolled back", out)
        self.assertUnchanged()


if __name__ == "__main__":
    unittest.main()
