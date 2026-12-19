#!/usr/bin/env python3
"""Art manifest validator and release gate (PerfectTap 1.2.1, plan §3.2 / §6).

Python 3 standard library only. Runs in CI (release-guards, ubuntu) with no Xcode.

Checks (default mode, every PR):
  1. Schema of docs/art/manifest.json; unique ids; exact counts per group
     (A 89 = 43 raster + 46 vector, B 10, C 12).
  2. ios/PerfectTap/Models/Art/ArtCatalog.swift mirrors the manifest exactly
     (ArtID cases, and group / subgroup / kind / status / label per entry).
  3. Every art id referenced from Swift through ArtCatalog / ArtID exists.
  4. Release gate:
       - UI code shows art ONLY through the gated renderers (ArtImage / ArtText /
         AvatarView, Components/Art), which draw an asset only when it is
         `approved`/`active` and bundled and otherwise keep today's rendering.
         A typed id (`ArtID.x`, `.x`) in app code is therefore a *gated reference*
         and is allowed while unapproved (B3, Wave 2). Bypassing the gate is an
         error: `ArtCatalog.imageName(` outside Models/Art + Components/Art,
         `Image("<art id>")` / `UIImage(named: "<art id>")` literals, or
         `.rawValue` taken from an art id in UI code;
       - an <id>.imageset holding an image file for a group A or C asset that is
         not `approved`/`active` is an error (unapproved art never ships);
       - a group C typed reference in app code must be approved (C is not wired
         in 1.2.1);
       - no group B id (string literal or typed case) anywhere in app code outside
         Models/Art (inactive avatars never reach UI, ShopItem or economy code);
       - `approved`/`active` requires provenance (approved_by, approved_on);
       - --release (version-aware, see docs/art/CI_GATE.md): every asset that is
         release-required at the app's marketing version must be approved, and
         a gated reference to a release-required unapproved asset is named.
  5. Release policy (every mode, fail closed): each group declares
     `required_from_version` (a version string, or null = never release-required;
     group B must be null), an asset may override it; the app version is read
     from MARKETING_VERSION in ios/PerfectTap/project.yml (the single source of
     CFBundleShortVersionString). A missing, duplicated or unparsable version or
     policy value is an error, never a silent pass.
  6. docs/art/ASSET_MANIFEST.md is up to date with the JSON.

Options:
  --root DIR    repository root (default: two levels above this script)
  --write-md    regenerate docs/art/ASSET_MANIFEST.md from the JSON, then validate
  --release     additionally require every asset release-required at the app's
                MARKETING_VERSION (manifest required_from_version <= version) to be
                approved/active (release/hotfix branches and PRs into them)
  --self-test   prove the checks catch violations on a temporary copy
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import tempfile

SCHEMA_VERSION = 2
EXPECTED = {"A": 89, "B": 10, "C": 12}
EXPECTED_A_KINDS = {"raster": 43, "vector": 46}
STATUSES = ["not-started", "concept-only", "master-received", "approved", "active"]
APPROVED = {"approved", "active"}
KINDS = ["raster", "vector", "procedural-excluded"]
REQUIRED = {
    "id": str, "group": str, "subgroup": str, "kind": str, "status": str,
    "display_size": (int, float), "export_sizes": dict, "replaces": dict,
    "accessibility_label": str, "provenance": dict,
}
ID_RE = re.compile(r"^[a-z][a-z0-9]*(_[a-z0-9]+)*$")
IMAGE_EXT = (".png", ".pdf", ".svg", ".jpg", ".jpeg", ".heic")

MANIFEST = "docs/art/manifest.json"
MANIFEST_MD = "docs/art/ASSET_MANIFEST.md"
APP = "ios/PerfectTap"
CATALOG_SWIFT = "ios/PerfectTap/Models/Art/ArtCatalog.swift"
XCASSETS = "ios/PerfectTap/Assets.xcassets"
APP_EXCLUDE_DIRS = {"PerfectTapTests", "PerfectTapUITests", "PerfectTapStoreKitTests", "build", "DerivedData"}
ART_CODE_DIRS = ("ios/PerfectTap/Models/Art/", "ios/PerfectTap/Components/Art/")
# Single source of the app's marketing version (CFBundleShortVersionString = $(MARKETING_VERSION)).
PROJECT_YML = "ios/PerfectTap/project.yml"
VERSION_RE = re.compile(r"^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){0,3}$")


def parse_version(value) -> tuple | None:
    """'1.2.1' -> (1, 2, 1, 0). None for anything that is not 1-4 dot-separated integers."""
    if not isinstance(value, str) or not VERSION_RE.match(value):
        return None
    parts = [int(p) for p in value.split(".")]
    return tuple(parts + [0] * (4 - len(parts)))


def read_text(path: str) -> str:
    with open(path, encoding="utf-8") as f:
        return f.read()


def write_text(path: str, text: str) -> None:
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def camel(snake: str) -> str:
    head, *rest = snake.split("_")
    return head + "".join(p[:1].upper() + p[1:] for p in rest)


def strip_comments(src: str) -> str:
    src = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)


# --------------------------------------------------------------------- markdown
def render_md(m: dict) -> str:
    assets = m["assets"]
    out = [
        "# PerfectTap art asset manifest",
        "",
        "<!-- GENERATED from docs/art/manifest.json by scripts/art/validate_manifest.py --write-md."
        " Do not edit by hand; CI fails if this file is stale. -->",
        "",
        f"Release {m.get('release', '?')}. Source of truth: `docs/art/manifest.json`. "
        "Pipeline: `scripts/art/export.sh`. Approvals: `docs/art/ART_PROVENANCE.md`.",
        "",
        "Release gate: an asset is release-required when the app's `MARKETING_VERSION` "
        "(`ios/PerfectTap/project.yml`) is at or above its group's `required_from_version` "
        "(`never` = not release-required). Policy: `docs/art/CI_GATE.md`.",
        "",
        "## Summary",
        "",
        "| Group | Meaning | Release-required from | Assets | Raster | Vector | Approved or active |",
        "|---|---|---|---:|---:|---:|---:|",
    ]
    for g in ("A", "B", "C"):
        ga = [a for a in assets if a["group"] == g]
        req = m["groups"][g]["required_from_version"] or "never"
        out.append(
            f"| {g} | {m['groups'][g]['description']} | {req} | {len(ga)} | "
            f"{sum(a['kind'] == 'raster' for a in ga)} | {sum(a['kind'] == 'vector' for a in ga)} | "
            f"{sum(a['status'] in APPROVED for a in ga)} |"
        )
    out.append(f"| **Total** | | | **{len(assets)}** | | | **{sum(a['status'] in APPROVED for a in assets)}** |")
    for g in ("A", "B", "C"):
        for sub, title in m["groups"][g]["subgroups"].items():
            rows = [a for a in assets if a["subgroup"] == sub]
            out += ["", f"## {sub} {title} ({len(rows)})", "",
                    "| id | kind | status | display pt | export | replaces | accessibility label |",
                    "|---|---|---|---:|---|---|---|"]
            for a in rows:
                exp = ", ".join(f"{k} {v}" if isinstance(v, int) else k for k, v in a["export_sizes"].items())
                emoji = " ".join(a["replaces"].get("emoji", []))
                refs = len(a["replaces"].get("refs", []))
                rep = (emoji + (f" ({refs} file{'s' if refs != 1 else ''})" if refs else "")).strip() or "-"
                override = f" (required from {a['required_from_version'] or 'never'})" \
                    if "required_from_version" in a else ""
                out.append(f"| `{a['id']}` | {a['kind']} | {a['status']}{override} | {a['display_size']} | {exp} | {rep} | "
                           f"{a['accessibility_label']} |")
    return "\n".join(out) + "\n"


# ------------------------------------------------------------------- validation
class Report:
    def __init__(self) -> None:
        self.errors: list[str] = []

    def err(self, msg: str) -> None:
        self.errors.append(msg)


def check_schema(m: dict, r: Report) -> list[dict]:
    for key in ("schema_version", "groups", "assets"):
        if key not in m:
            r.err(f"manifest: missing top-level key '{key}'")
    if "schema_version" in m and m["schema_version"] != SCHEMA_VERSION:
        r.err(f"manifest: schema_version {m['schema_version']!r} is not supported (expected {SCHEMA_VERSION})")
    assets = m.get("assets")
    if not isinstance(assets, list):
        r.err("manifest: 'assets' must be a list")
        return []
    groups = m.get("groups", {})
    if not isinstance(groups, dict):
        r.err("manifest: 'groups' must be an object")
        groups = {}
    for g in groups:
        if g not in EXPECTED:
            r.err(f"manifest: unknown group '{g}' (allowed: {sorted(EXPECTED)})")
    for g in EXPECTED:
        if not isinstance(groups.get(g), dict):
            r.err(f"manifest: group '{g}' is not declared")
    seen: set[str] = set()
    for i, a in enumerate(assets):
        where = f"assets[{i}] ({a.get('id', '?') if isinstance(a, dict) else '?'})"
        if not isinstance(a, dict):
            r.err(f"{where}: not an object")
            continue
        for key, typ in REQUIRED.items():
            if key not in a:
                r.err(f"{where}: missing '{key}'")
            elif not isinstance(a[key], typ) or isinstance(a[key], bool):
                r.err(f"{where}: '{key}' has wrong type")
        aid = a.get("id", "")
        if isinstance(aid, str):
            if not ID_RE.match(aid):
                r.err(f"{where}: id must be lower_snake_case")
            if aid in seen:
                r.err(f"duplicate id: {aid}")
            seen.add(aid)
        if a.get("group") not in EXPECTED:
            r.err(f"{where}: group must be one of A/B/C")
        elif a.get("subgroup") not in (groups.get(a["group"]) or {}).get("subgroups", {}):
            r.err(f"{where}: subgroup '{a.get('subgroup')}' not declared for group {a['group']}")
        if a.get("kind") not in KINDS:
            r.err(f"{where}: kind must be one of {KINDS}")
        if a.get("status") not in STATUSES:
            r.err(f"{where}: status must be one of {STATUSES}")
        if isinstance(a.get("display_size"), (int, float)) and a["display_size"] <= 0:
            r.err(f"{where}: display_size must be > 0")
        if isinstance(a.get("export_sizes"), dict) and not a["export_sizes"]:
            r.err(f"{where}: export_sizes is empty")
        rep = a.get("replaces")
        if isinstance(rep, dict) and not (isinstance(rep.get("emoji"), list) and isinstance(rep.get("refs"), list)):
            r.err(f"{where}: replaces needs 'emoji' and 'refs' lists")
        if isinstance(a.get("accessibility_label"), str) and not a["accessibility_label"].strip():
            r.err(f"{where}: accessibility_label is empty")
        if a.get("status") in APPROVED:
            prov = a.get("provenance") or {}
            missing = [k for k in ("approved_by", "approved_on") if not prov.get(k)]
            if missing:
                r.err(f"{where}: status '{a['status']}' requires provenance {missing} (see ART_PROVENANCE.md)")
    return [a for a in assets if isinstance(a, dict)]


def check_release_policy(m: dict, assets: list[dict], r: Report) -> dict:
    """asset id -> required-from version tuple (None = never release-required). Fails closed."""
    groups = m.get("groups") if isinstance(m.get("groups"), dict) else {}
    group_req: dict[str, tuple | None] = {}
    for g in EXPECTED:
        decl = groups.get(g)
        if not isinstance(decl, dict):
            continue  # reported by check_schema
        if "required_from_version" not in decl:
            r.err(f"release policy: group {g} has no 'required_from_version' (use a version string or null)")
            continue
        raw = decl["required_from_version"]
        if raw is None:
            group_req[g] = None
        elif parse_version(raw) is None:
            r.err(f"release policy: group {g} required_from_version {raw!r} is not a version like '1.2.1'")
            continue
        else:
            group_req[g] = parse_version(raw)
        if g == "B" and group_req[g] is not None:
            r.err("release policy: group B is never displayed; its required_from_version must be null")
    effective: dict[str, tuple | None] = {}
    for a in assets:
        aid, g = a.get("id"), a.get("group")
        if not isinstance(aid, str) or g not in EXPECTED:
            continue
        if "required_from_version" in a:
            raw = a["required_from_version"]
            if raw is not None and parse_version(raw) is None:
                r.err(f"release policy: {aid} required_from_version {raw!r} is not a version like '1.2.1'")
                continue
            if g == "B" and raw is not None:
                r.err(f"release policy: {aid} is group B (never displayed); required_from_version must be null")
                continue
            effective[aid] = parse_version(raw) if raw is not None else None
        elif g in group_req:
            effective[aid] = group_req[g]
    return effective


def read_app_version(root: str, r: Report) -> tuple[str | None, tuple | None]:
    """MARKETING_VERSION from project.yml: exactly one distinct, parsable value, or an error."""
    path = os.path.join(root, PROJECT_YML)
    try:
        src = read_text(path)
    except OSError as e:
        r.err(f"release policy: cannot read app version from {PROJECT_YML} ({e})")
        return None, None
    values = []
    for line in src.splitlines():
        mm = re.match(r"^\s*MARKETING_VERSION\s*:\s*(.*?)\s*$", line)
        if mm:
            v = re.sub(r"\s+#.*$", "", mm.group(1)).strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
                v = v[1:-1]
            values.append(v)
        sv = re.match(r"^\s*CFBundleShortVersionString\s*:\s*(.*?)\s*$", line)
        if sv and re.sub(r"\s+#.*$", "", sv.group(1)).strip().strip("'\"") != "$(MARKETING_VERSION)":
            r.err(f"release policy: {PROJECT_YML} CFBundleShortVersionString must be $(MARKETING_VERSION) "
                  f"(found {sv.group(1)!r}); the gate reads MARKETING_VERSION")
    distinct = sorted(set(values))
    if not distinct:
        r.err(f"release policy: no MARKETING_VERSION in {PROJECT_YML}; cannot decide release-required art")
        return None, None
    if len(distinct) > 1:
        r.err(f"release policy: {PROJECT_YML} declares several MARKETING_VERSION values {distinct}; "
              "the gate needs exactly one")
        return None, None
    parsed = parse_version(distinct[0])
    if parsed is None:
        r.err(f"release policy: MARKETING_VERSION {distinct[0]!r} in {PROJECT_YML} is not a version like '1.2.1'")
        return distinct[0], None
    return distinct[0], parsed


def check_counts(assets: list[dict], m: dict, r: Report) -> dict:
    counts = {g: sum(a.get("group") == g for a in assets) for g in EXPECTED}
    for g, n in EXPECTED.items():
        if counts[g] != n:
            r.err(f"group {g}: expected {n} assets, found {counts[g]}")
        declared = m.get("groups", {}).get(g, {}).get("expected_count")
        if declared != n:
            r.err(f"group {g}: manifest expected_count {declared} != {n}")
    a_kinds = {k: sum(a.get("group") == "A" and a.get("kind") == k for a in assets) for k in EXPECTED_A_KINDS}
    for k, n in EXPECTED_A_KINDS.items():
        if a_kinds[k] != n:
            r.err(f"group A: expected {n} {k}, found {a_kinds[k]}")
    if len(assets) != sum(EXPECTED.values()):
        r.err(f"total: expected {sum(EXPECTED.values())} assets, found {len(assets)}")
    return {"total": len(assets), **counts, "A_raster": a_kinds["raster"], "A_vector": a_kinds["vector"],
            "approved": sum(a.get("status") in APPROVED for a in assets)}


def parse_catalog_swift(src: str, r: Report) -> tuple[dict, list[tuple]]:
    src = strip_comments(src)
    enum = re.search(r"enum\s+ArtID\s*:\s*String[^{]*\{(.*?)\n\}", src, flags=re.S)
    cases: dict[str, str] = {}
    if not enum:
        r.err(f"{CATALOG_SWIFT}: enum ArtID not found")
    else:
        for name, raw in re.findall(r'case\s+(\w+)\s*=\s*"([^"]+)"', enum.group(1)):
            if name in cases:
                r.err(f"{CATALOG_SWIFT}: duplicate ArtID case {name}")
            cases[name] = raw
    rows = re.findall(r'ArtEntry\(\s*\.(\w+)\s*,\s*\.(\w+)\s*,\s*"([^"]+)"\s*,\s*\.(\w+)\s*,\s*\.(\w+)\s*,\s*"([^"]*)"\s*\)', src)
    return cases, rows


SWIFT_KIND = {"raster": "raster", "vector": "vector", "proceduralExcluded": "procedural-excluded"}
SWIFT_STATUS = {"notStarted": "not-started", "conceptOnly": "concept-only", "masterReceived": "master-received",
                "approved": "approved", "active": "active"}


def check_swift_mirror(root: str, assets: list[dict], r: Report) -> dict:
    path = os.path.join(root, CATALOG_SWIFT)
    if not os.path.isfile(path):
        r.err(f"{CATALOG_SWIFT}: missing")
        return {}
    cases, rows = parse_catalog_swift(read_text(path), r)
    by_id = {a["id"]: a for a in assets}
    for name, raw in cases.items():
        if raw not in by_id:
            r.err(f"ArtID.{name} = \"{raw}\" is not in the manifest")
        elif camel(raw) != name:
            r.err(f"ArtID.{name}: case name should be {camel(raw)}")
    for aid in by_id:
        if aid not in cases.values():
            r.err(f"manifest id {aid} has no ArtID case")
    seen = set()
    for case, group, sub, kind, status, label in rows:
        raw = cases.get(case)
        if raw is None:
            r.err(f"ArtEntry(.{case}): unknown ArtID case")
            continue
        if case in seen:
            r.err(f"ArtEntry(.{case}): listed twice")
        seen.add(case)
        a = by_id.get(raw)
        if not a:
            continue
        actual = (group.upper(), sub, SWIFT_KIND.get(kind, kind), SWIFT_STATUS.get(status, status), label)
        wanted = (a["group"], a["subgroup"], a["kind"], a["status"], a["accessibility_label"])
        for field, got, want in zip(("group", "subgroup", "kind", "status", "accessibility_label"), actual, wanted):
            if got != want:
                r.err(f"ArtEntry(.{case}): {field} is '{got}' in Swift but '{want}' in the manifest")
    for case in cases:
        if case not in seen:
            r.err(f"ArtID.{case}: no ArtEntry row in ArtCatalog.entries")
    return cases


def app_swift_files(root: str):
    base = os.path.join(root, APP)
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = [d for d in dirnames if d not in APP_EXCLUDE_DIRS and not d.endswith((".xcodeproj", ".xcassets"))]
        for f in filenames:
            if f.endswith(".swift"):
                full = os.path.join(dirpath, f)
                yield os.path.relpath(full, root).replace(os.sep, "/"), full


def wired_imagesets(root: str) -> dict[str, str]:
    """asset id -> imageset path, for imagesets that actually hold an image file."""
    found: dict[str, str] = {}
    base = os.path.join(root, XCASSETS)
    for dirpath, dirnames, filenames in os.walk(base):
        name = os.path.basename(dirpath)
        if name.endswith(".imageset") and any(f.lower().endswith(IMAGE_EXT) for f in filenames):
            found[name[: -len(".imageset")]] = os.path.relpath(dirpath, root)
    return found


def check_references_and_gate(root: str, assets: list[dict], cases: dict, r: Report, release: bool,
                              required: set[str], version_str: str | None) -> None:
    by_id = {a["id"]: a for a in assets}
    case_to_id = {name: raw for name, raw in cases.items()}
    group_b = {a["id"] for a in assets if a["group"] == "B"}
    wired: dict[str, list[str]] = {}

    raw_ref = re.compile(r'(?:ArtID\s*\(\s*rawValue\s*:|ArtCatalog\.\w+\(\s*(?:rawID\s*:)?)\s*"([^"]*)"')
    id_alt = "|".join(map(re.escape, sorted(by_id, key=len, reverse=True)))
    literal_image = re.compile(r'(?:\bImage\s*\(|UIImage\s*\(\s*named\s*:)\s*"(' + id_alt + r')"') if by_id else None
    bypass_call = re.compile(r"\bArtCatalog\.imageName\s*\(")
    gated: dict[str, list[str]] = {}
    typed_ref = re.compile(r"(?:ArtID)?\.(" + "|".join(map(re.escape, sorted(case_to_id, key=len, reverse=True))) + r")\b") \
        if case_to_id else None
    b_literal = re.compile(r'"(' + "|".join(map(re.escape, sorted(group_b))) + r')"') if group_b else None

    for rel, full in app_swift_files(root):
        if rel == CATALOG_SWIFT:
            continue
        src = strip_comments(read_text(full))
        in_art_code = rel.startswith(ART_CODE_DIRS)
        for m in raw_ref.finditer(src):
            if m.group(1) not in by_id:
                r.err(f"{rel}: art id \"{m.group(1)}\" is not in the manifest")
            elif not in_art_code:
                gated.setdefault(m.group(1), []).append(rel)
        if not in_art_code:
            if bypass_call.search(src):
                r.err(f"{rel}: ArtCatalog.imageName( bypasses the art gate; use ArtImage / ArtText / AvatarView")
            if literal_image:
                for m in literal_image.finditer(src):
                    r.err(f"{rel}: Image/UIImage literal \"{m.group(1)}\" bypasses the art gate")
        if typed_ref:
            for m in typed_ref.finditer(src):
                aid = case_to_id[m.group(1)]
                if not in_art_code:
                    gated.setdefault(aid, []).append(rel)
                    if re.match(r"\s*\.rawValue\b", src[m.end():]):
                        r.err(f"{rel}: .{m.group(1)}.rawValue bypasses the art gate")
                if aid in group_b:
                    r.err(f"{rel}: group B (inactive) art .{m.group(1)} referenced in app code")
        if b_literal and not rel.startswith("ios/PerfectTap/Models/Art/"):
            for m in b_literal.finditer(src):
                r.err(f"{rel}: group B (inactive) id \"{m.group(1)}\" appears in app code")

    for aid, path in wired_imagesets(root).items():
        if aid in by_id:
            wired.setdefault(aid, []).append(path)

    for aid, where in sorted(wired.items()):
        a = by_id.get(aid)
        if a and a["group"] in ("A", "C") and a["status"] not in APPROVED:
            r.err(f"release gate: {aid} (group {a['group']}, status {a['status']}) is wired for display in "
                  f"{sorted(set(where))} but is not approved")

    for aid, where in sorted(gated.items()):
        a = by_id.get(aid)
        if not a or a["status"] in APPROVED:
            continue
        if a["group"] == "C":
            r.err(f"release gate: group C {aid} is referenced in {sorted(set(where))} but C is not wired in 1.2.1 "
                  f"(status {a['status']})")
        elif release and aid in required:
            r.err(f"--release: {aid} (status {a['status']}) is referenced as display art in {sorted(set(where))} "
                  f"but is not approved; required for app version {version_str}, Release would show the fallback")

    if release:
        pending = [a["id"] for a in assets if a["id"] in required and a["status"] not in APPROVED]
        if pending:
            r.err(f"--release: {len(pending)} assets release-required at app version {version_str} are not approved "
                  f"(e.g. {', '.join(pending[:5])})")


def validate(root: str, write_md: bool = False, release: bool = False, quiet: bool = False) -> tuple[list[str], dict]:
    r = Report()
    mpath = os.path.join(root, MANIFEST)
    try:
        m = json.loads(read_text(mpath))
    except (OSError, ValueError) as e:
        return [f"{MANIFEST}: cannot load ({e})"], {}
    if not isinstance(m, dict):
        return [f"{MANIFEST}: top level must be an object"], {}
    assets = check_schema(m, r)
    counts = check_counts(assets, m, r)
    req_from = check_release_policy(m, assets, r)
    version_str, version = read_app_version(root, r)
    required = {aid for aid, v in req_from.items() if v is not None and version is not None and version >= v}
    counts.update(app_version=version_str or "?", required=len(required),
                  required_pending=sum(a["id"] in required and a.get("status") not in APPROVED for a in assets))
    if release and version is None:
        r.err("--release: app version unknown; refusing to decide release-required art (fail closed)")
    cases = check_swift_mirror(root, assets, r)
    check_references_and_gate(root, assets, cases, r, release, required, version_str)

    md_path = os.path.join(root, MANIFEST_MD)
    if not r.errors or write_md:
        try:
            expected_md = render_md(m)
        except (KeyError, TypeError) as e:
            r.err(f"{MANIFEST_MD}: cannot render ({e})")
            expected_md = None
        if expected_md is not None:
            if write_md:
                write_text(md_path, expected_md)
            elif not os.path.isfile(md_path) or read_text(md_path) != expected_md:
                r.err(f"{MANIFEST_MD} is stale: run scripts/art/validate_manifest.py --write-md")
    return r.errors, counts


# -------------------------------------------------------------------- self-test
def self_test(root: str) -> int:
    def copy_tree() -> str:
        tmp = tempfile.mkdtemp(prefix="art-selftest-")
        shutil.copytree(os.path.join(root, "docs/art"), os.path.join(tmp, "docs/art"))
        shutil.copytree(os.path.join(root, APP), os.path.join(tmp, APP),
                        ignore=shutil.ignore_patterns("*.xcodeproj", "build", "DerivedData", "*.png", "*.pdf"))
        reset_approvals(tmp)
        return tmp

    def reset_approvals(tmp: str) -> None:
        """Every case starts with group A delivered but unapproved, whatever the owner
        has approved in the real repository since."""
        shutil.rmtree(os.path.join(tmp, XCASSETS, "Art", "A"), ignore_errors=True)
        mp = os.path.join(tmp, MANIFEST)
        m = json.loads(read_text(mp))
        swift = read_text(os.path.join(tmp, CATALOG_SWIFT))
        for a in m["assets"]:
            if a["status"] in APPROVED:
                a["status"] = "master-received"
                for key in ("approved_by", "approved_on", "approval_message"):
                    a["provenance"].pop(key, None)
                swift = with_swift_status(swift, a["id"], "master-received")
        write_text(mp, json.dumps(m, ensure_ascii=False, indent=2))
        write_text(os.path.join(tmp, CATALOG_SWIFT), swift)
        write_text(os.path.join(tmp, MANIFEST_MD), render_md(m))

    def with_swift_status(src: str, aid: str, status: str) -> str:
        swift_status = {v: k for k, v in SWIFT_STATUS.items()}[status]
        return re.sub(r"(ArtEntry\(\." + camel(aid) + r",[^)]*?)\.\w+(, \"[^\"]*\"\))",
                      r"\1." + swift_status + r"\2", src, count=1)

    def edit(path: str, fn) -> None:
        src = read_text(path)
        new = fn(src)
        assert new != src, f"self-test mutation did not apply to {path}"
        write_text(path, new)

    def view_file(tmp: str) -> str:
        p = os.path.join(tmp, APP, "Views/SelfTestArtView.swift")
        os.makedirs(os.path.dirname(p), exist_ok=True)
        return p

    def put_imageset(tmp: str, aid: str, group: str) -> None:
        d = os.path.join(tmp, XCASSETS, "Art", group, f"{aid}.imageset")
        os.makedirs(d, exist_ok=True)
        open(os.path.join(d, f"{aid}@3x.png"), "wb").write(b"\x89PNG\r\n\x1a\n")

    def set_status(tmp: str, aid: str, status: str, provenance: dict) -> None:
        mp = os.path.join(tmp, MANIFEST)
        m = json.load(open(mp, encoding="utf-8"))
        for a in m["assets"]:
            if a["id"] == aid:
                a["status"], a["provenance"] = status, provenance
        json.dump(m, open(mp, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
        edit(os.path.join(tmp, CATALOG_SWIFT), lambda s: with_swift_status(s, aid, status))

    prov = {"approved_by": "self-test", "approved_on": "2026-01-01"}
    cases = [
        ("baseline passes", True, lambda t: None),
        ("group B literal in UI code", False,
         lambda t: open(view_file(t), "w").write('let a = "avatar_knight"\n')),
        ("group B typed case in UI code", False,
         lambda t: open(view_file(t), "w").write("let a = ArtID.avatarGhost\n")),
        ("unknown id via ArtID(rawValue:)", False,
         lambda t: open(view_file(t), "w").write('let a = ArtID(rawValue: "trophy_platinum")\n')),
        ("unapproved group A typed reference", False,
         lambda t: open(view_file(t), "w").write("let v = Image(ArtCatalog.imageName(.trophyGold))\n")),
        ("gated ArtImage reference to unapproved group A passes", True,
         lambda t: open(view_file(t), "w").write("let v = ArtImage(.trophyGold, size: 1) { EmptyView() }\n")),
        ("Image(\"<art id>\") literal bypass", False,
         lambda t: open(view_file(t), "w").write('let v = Image("trophy_gold")\n')),
        ("UIImage(named: \"<art id>\") literal bypass", False,
         lambda t: open(view_file(t), "w").write('let v = UIImage(named: "coin_single")\n')),
        ("art id .rawValue bypass", False,
         lambda t: open(view_file(t), "w").write("let v = Image(ArtID.coinSingle.rawValue)\n")),
        ("unapproved group C typed reference", False,
         lambda t: open(view_file(t), "w").write("let v = ArtImage(.cosPawButton, size: 1) { EmptyView() }\n")),
        ("unapproved group A imageset", False, lambda t: put_imageset(t, "trophy_gold", "A")),
        ("unapproved group C imageset", False, lambda t: put_imageset(t, "cos_paw_button", "C")),
        ("approved without provenance", False, lambda t: set_status(t, "trophy_gold", "approved", {})),
        ("Swift status out of sync", False,
         lambda t: edit(os.path.join(t, CATALOG_SWIFT),
                        lambda s: with_swift_status(s, "coin_pile", "approved"))),
        ("duplicate manifest id", False,
         lambda t: edit(os.path.join(t, MANIFEST), lambda s: s.replace('"id": "coin_pile"', '"id": "coin_stack"'))),
        ("ArtID case missing from manifest", False,
         lambda t: edit(os.path.join(t, CATALOG_SWIFT),
                        lambda s: s.replace('case coinPile = "coin_pile"', 'case coinPile = "coin_heap"'))),
        ("stale ASSET_MANIFEST.md", False,
         lambda t: edit(os.path.join(t, MANIFEST_MD), lambda s: s + "\nhand edit\n")),
        ("approved + provenance + imageset + gated reference passes", True,
         lambda t: (set_status(t, "trophy_gold", "approved", prov), put_imageset(t, "trophy_gold", "A"),
                    open(view_file(t), "w").write("let v = ArtImage(.trophyGold, size: 1) { EmptyView() }\n"),
                    validate(t, write_md=True))),
    ]
    failures = 0
    for name, should_pass, mutate in cases:
        tmp = copy_tree()
        try:
            mutate(tmp)
            errors, _ = validate(tmp)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        ok = (not errors) == should_pass
        failures += not ok
        print(f"  {'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f" -> {errors[:3]}"))
    def set_version(tmp: str, version: str) -> None:
        p = os.path.join(tmp, PROJECT_YML)
        src, n = re.subn(r'MARKETING_VERSION:\s*"[^"]*"', f'MARKETING_VERSION: "{version}"',
                         read_text(p))
        assert n == 1, f"self-test: expected one MARKETING_VERSION in {p}"
        write_text(p, src)

    # Version-aware --release (full matrix: scripts/art/test_validate_manifest.py).
    for version, should_block in (("1.2.0", False), ("1.2.0.1", False), ("1.2.1", True), ("1.2.2", True)):
        tmp = copy_tree()
        try:
            set_version(tmp, version)
            rel_errors, _ = validate(tmp, release=True)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        blocked = any(e.startswith("--release") for e in rel_errors)
        ok = blocked == should_block and (should_block or not rel_errors)
        failures += not ok
        print(f"  {'ok  ' if ok else 'FAIL'} --release at app version {version} "
              f"{'blocks' if should_block else 'passes'} with unapproved group A" + ("" if ok else f" -> {rel_errors[:3]}"))
    # --release names a gated reference to an unapproved, release-required group A asset.
    tmp = copy_tree()
    try:
        set_version(tmp, "1.2.1")
        open(view_file(tmp), "w").write("let v = ArtImage(.trophySilver, size: 1) { EmptyView() }\n")
        rel_errors, _ = validate(tmp, release=True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    ok = any("trophy_silver" in e and "referenced as display art" in e for e in rel_errors)
    failures += not ok
    print(f"  {'ok  ' if ok else 'FAIL'} --release fails on a gated reference to unapproved group A")
    print("self-test: " + ("PASS" if not failures else f"{failures} FAILED"))
    return 0 if not failures else 1


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))
    ap.add_argument("--write-md", action="store_true")
    ap.add_argument("--release", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test(args.root)
    errors, counts = validate(args.root, write_md=args.write_md, release=args.release)
    if counts:
        print("art manifest: total {total} | A {A} (raster {A_raster}, vector {A_vector}) | B {B} | C {C} | "
              "approved/active {approved}".format(**counts))
        print("art release policy: app version {app_version} | release-required {required} | "
              "required and not approved {required_pending}".format(**counts))
    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        print(f"art manifest: FAILED ({len(errors)} error(s))", file=sys.stderr)
        return 1
    print("art manifest: OK" + (" (release)" if args.release else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
