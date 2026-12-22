#!/usr/bin/env python3
"""Record the owner's art approval (PerfectTap 1.2.1). The ONLY tool that sets `approved`.

WHO MAY RUN THIS
  Only after the owner has explicitly approved the assets in a chat message
  ("I approve A10 ..."), and only for exactly the assets that message names.
  An agent, a script, CI or a review sheet never approves art. Do not run this to
  get past the release gate (docs/art/CI_GATE.md). The owner's message is quoted in
  the provenance record (--owner-message), together with the approver and date.

WHAT IT DOES (all or nothing)
  1. Resolves the assets: explicit ids, or --subgroup A10 (every asset of the
     subgroup; the whole subgroup must be ready).
  2. Refuses the whole run if any asset is not `master-received`, is group B
     (never displayed), fails intake (scripts/art/intake.py checks), or its file's
     SHA-256 differs from the one intake recorded (the reviewed file).
  3. Sets status `approved` and provenance approved_by / approved_on /
     approval_message in docs/art/manifest.json, the same status in
     ios/PerfectTap/Models/Art/ArtCatalog.swift, appends one entry per asset to
     docs/art/ART_PROVENANCE.md and regenerates docs/art/ASSET_MANIFEST.md.
  4. Runs scripts/art/export.sh for those ids (Assets.xcassets/Art/<group>/<id>.imageset).
  5. Validates (scripts/art/validate_manifest.py). Any failure restores every file
     and removes the imagesets this run created.

Usage (only after the owner's explicit approval message):
  python3 scripts/art/approve.py --approver "<owner name>" --date YYYY-MM-DD \
      --owner-message "<the owner's approval message, verbatim>" --subgroup A10
  python3 scripts/art/approve.py --approver ... --date ... --owner-message ... coin_single coin_stack
  Add --dry-run to check without changing anything; --no-export to skip step 4.

After a first approval, the Swift tests that assert "nothing is approved yet"
(ArtCatalogTests.testNothingIsApprovedYet, ArtFallbackTests.testNoReleaseOverrideTodayEverythingFallsBack)
must be updated in the same commit, and an Xcode build + tests must run.
"""
from __future__ import annotations

import argparse
import datetime
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import intake  # noqa: E402
import validate_manifest as vm  # noqa: E402

PROVENANCE = "docs/art/ART_PROVENANCE.md"
EXPORT = "scripts/art/export.sh"
APPROVED = "approved"
# An approval names a person. These are refused so an agent or tool cannot record itself.
NON_OWNER = re.compile(r"\b(claude|agent|bot|ci|automation|fixture|self-test|system|assistant)\b", re.I)


class Refused(Exception):
    pass


def parse_date(value: str) -> str:
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value or ""):
        raise Refused(f"--date must be YYYY-MM-DD, got {value!r}")
    try:
        datetime.date.fromisoformat(value)
    except ValueError:
        raise Refused(f"--date {value!r} is not a real date") from None
    return value


def resolve_ids(m: dict, ids: list[str], subgroups: list[str]) -> list[str]:
    by_id = {a["id"]: a for a in m["assets"]}
    declared = {s for g in m["groups"].values() for s in g.get("subgroups", {})}
    out: list[str] = []
    for sub in subgroups:
        if sub not in declared:
            raise Refused(f"unknown subgroup {sub!r}")
        out += [a["id"] for a in m["assets"] if a["subgroup"] == sub]
    for aid in ids:
        if aid not in by_id:
            raise Refused(f"unknown asset id {aid!r}")
        out.append(aid)
    seen: set[str] = set()
    unique = [i for i in out if not (i in seen or seen.add(i))]
    if not unique:
        raise Refused("name the approved assets: explicit ids or --subgroup")
    return unique


def eligibility(root: str, m: dict, ids: list[str]) -> list[str]:
    """Reasons to refuse; empty when every asset may be approved."""
    by_id = {a["id"]: a for a in m["assets"]}
    problems: list[str] = []
    for aid in ids:
        a = by_id[aid]
        if a["group"] == "B":
            problems.append(f"{aid}: group B is inactive and never displayed; it is not approved for 1.2.1")
            continue
        if a["kind"] not in ("raster", "vector"):
            problems.append(f"{aid}: kind {a['kind']} has no master to approve")
            continue
        if a["status"] != intake.RECEIVED:
            problems.append(f"{aid}: status is {a['status']}; only {intake.RECEIVED} assets can be approved "
                            "(deliver the file and run scripts/art/intake.py --mark first)")
            continue
        file_problems, digest = intake.check_asset_file(root, a)
        problems += [f"{aid}: {p}" for p in file_problems]
        recorded = (a.get("provenance") or {}).get("master_sha256")
        if not file_problems and recorded != digest:
            problems.append(f"{aid}: file differs from the one intake recorded (sha256); run "
                            "scripts/art/intake.py --mark and have the owner review the new file")
    return problems


def provenance_entry(a: dict, approver: str, date: str, message: str, notes: str,
                     generated_by: str | None, edits: str) -> str:
    prov = a.get("provenance") or {}
    if a["kind"] == "raster":
        tool = "ChatGPT Image Generation (owner account)"
        prompt = (f"Suggested prompt for {a['id']} in docs/art/OWNER_ART_DELIVERY_1.2.1.he.md "
                  "(owner: note any change to it here)")
        by = generated_by or f"{approver} (owner)"
        rights = "Generated in the owner's ChatGPT account under OpenAI's terms; no third-party characters or IP requested"
        if "ChatGPT" not in prov.get("tool", "ChatGPT"):   # made another way: keep what the manifest recorded
            tool, prompt = prov["tool"], prov.get("prompt") or "n/a"
            by = generated_by or "PerfectTap art agent (Claude), for owner review"
            rights = "Original work made for PerfectTap; no third-party models, images or fonts"
    else:
        tool = "original vector (hand-written SVG geometry)"
        prompt = "n/a (vector). Source: design/art/source/build_vector_candidates.py"
        by = generated_by or "PerfectTap art agent (Claude), for owner review"
        rights = "Original work made for PerfectTap; no fonts, emoji sets, clip-art or third-party sources"
    return "\n".join([
        f"### {a['id']}",
        f"- Group / subgroup: {a['group']} / {a['subgroup']}",
        f"- Kind: {a['kind']}",
        f"- Status: {APPROVED}",
        f"- Tool: {tool}",
        f"- Prompt: {prompt}",
        f"- Generated on: {prov.get('received_on', 'unknown')} (received by intake)",
        f"- Generated by: {by}",
        f"- Master file: {prov.get('master_file', intake.master_rel(a))}",
        f"- Master SHA-256: {prov.get('master_sha256', 'unknown')}",
        f"- Edits after generation: {edits}",
        f"- Rights: {rights}",
        f"- Approved by: {approver}",
        f"- Approved on: {date}",
        f"- Owner approval message: \"{message}\"",
        f"- Review notes: {notes}",
        "",
    ])


def append_provenance(root: str, entries: list[str]) -> None:
    path = os.path.join(root, PROVENANCE)
    text = vm.read_text(path)
    block = "\n".join(entries)
    if "_None yet._" in text:
        text = text.replace("_None yet._\n", block, 1).replace("_None yet._", block, 1)
    else:
        text = text.rstrip("\n") + "\n\n" + block
    vm.write_text(path, text.rstrip("\n") + "\n")


def run_export(root: str, ids: list[str]) -> tuple[int, str]:
    proc = subprocess.run(["bash", os.path.join(root, EXPORT), *ids], cwd=root,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return proc.returncode, proc.stdout


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("ids", nargs="*", help="asset ids the owner approved")
    ap.add_argument("--subgroup", action="append", default=[], help="approve every asset of a subgroup (repeatable)")
    ap.add_argument("--approver", required=True, help="the owner's name, as in the approval message")
    ap.add_argument("--date", required=True, help="approval date, YYYY-MM-DD")
    ap.add_argument("--owner-message", required=True, help="the owner's explicit approval message, verbatim")
    ap.add_argument("--notes", default="Reviewed on design/art/review/index.html at 24/32/64/120 pt on black and card",
                    help="review notes for ART_PROVENANCE.md")
    ap.add_argument("--generated-by", default=None)
    ap.add_argument("--edits", default="none reported")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-export", action="store_true")
    ap.add_argument("--root", default=os.path.abspath(os.path.join(HERE, "..", "..")))
    args = ap.parse_args(argv)
    root = args.root

    try:
        approver = args.approver.strip()
        if not approver or NON_OWNER.search(approver):
            raise Refused(f"--approver must be the owner's name, got {args.approver!r}")
        message = " ".join(args.owner_message.split())
        if not message:
            raise Refused("--owner-message must quote the owner's explicit approval")
        date = parse_date(args.date)
        m = intake.load_manifest(root)
        ids = resolve_ids(m, args.ids, args.subgroup)
        problems = eligibility(root, m, ids)
        if problems:
            raise Refused("\n".join(problems))
    except Refused as e:
        for line in str(e).splitlines():
            print(f"REFUSED: {line}", file=sys.stderr)
        print("approve: nothing changed", file=sys.stderr)
        return 1

    print(f"approve: {len(ids)} assets eligible: {', '.join(ids)}")
    if args.dry_run:
        print("approve: dry run, nothing changed")
        return 0

    by_id = {a["id"]: a for a in m["assets"]}
    entries = []
    for aid in ids:
        a = by_id[aid]
        a["status"] = APPROVED
        a["provenance"].update(approved_by=approver, approved_on=date, approval_message=message)
        entries.append(provenance_entry(a, approver, date, message, args.notes, args.generated_by, args.edits))

    snap = intake.Snapshot(root, (PROVENANCE,))
    created = [os.path.join(root, vm.XCASSETS, "Art", by_id[i]["group"], f"{i}.imageset") for i in ids]
    preexisting = {p for p in created if os.path.exists(p)}

    def rollback(errors: list[str]) -> int:
        snap.restore()
        snap_other.restore()
        for p in created:
            if p not in preexisting and os.path.isdir(p):
                shutil.rmtree(p)
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        print("approve: rolled back, nothing changed", file=sys.stderr)
        return 1

    snap_other = intake.Snapshot(root, (vm.MANIFEST, vm.CATALOG_SWIFT, vm.MANIFEST_MD))
    append_provenance(root, entries)
    errors = intake.apply_statuses(root, m, {aid: APPROVED for aid in ids})
    if errors:
        return rollback(errors)
    if not args.no_export:
        code, out = run_export(root, ids)
        print(out.rstrip())
        if code != 0:
            return rollback([f"{EXPORT} failed (exit {code})"])
        errors, _ = vm.validate(root)
        if errors:
            return rollback(errors)
    print(f"approve: {len(ids)} assets approved by {approver} on {date}"
          + ("" if args.no_export else " and exported"))
    print("Next: review the diff, update the Swift 'nothing approved yet' tests if this is the first approval, "
          "run the Xcode build + tests, then commit everything together.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
