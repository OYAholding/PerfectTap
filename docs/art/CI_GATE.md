# Art CI gate: version-aware release policy

Script: `scripts/art/validate_manifest.py`. Regression tests: `scripts/art/test_validate_manifest.py`.
Data: `docs/art/manifest.json` (schema_version 2). Fixes QA finding F-W2-11: a 1.2.0.x hotfix must not
be blocked by 1.2.1 artwork, and 1.2.1 must not ship with any group A asset unapproved.

## Which art is release-required

Two inputs decide it. Branch names do not.

1. **App version.** This is `MARKETING_VERSION` in `ios/PerfectTap/project.yml`, which is the single
   source of `CFBundleShortVersionString` (`$(MARKETING_VERSION)`). It accepts 1 to 4 numeric parts
   (`1.2.0`, `1.2.0.1`). Missing parts count as 0.
2. **Manifest policy.** Every group declares `required_from_version`:

   | Group | required_from_version | Meaning |
   |---|---|---|
   | A | `1.2.1` | Required for every release at 1.2.1 or later |
   | B | `null` (must be null) | Never required, never displayed |
   | C | `null` | Optional, not required |

   An asset can override its group's value with its own `required_from_version` (a version or `null`).
   A group B asset can never be made required. The tests pin group A to `1.2.1` with no per-asset
   overrides, so a change to that policy also has to change the tests.

An asset is **release-required** when its required version is not null and the app version is at least
that value. Requirements accumulate: anything required at version X stays required at every later
version.

## Modes

| Mode | Where it runs | What it enforces |
|---|---|---|
| default | Every CI run (`release-guards`) | Schema, counts and Swift mirror. Release policy and app version must be valid (fail closed). No group B id in app code outside `Models/Art`. No gate bypass (`ArtCatalog.imageName(`, `Image("<id>")`, `UIImage(named: "<id>")`, `.rawValue`). No unapproved group A or C imageset with an image. No unapproved group C reference. Approvals need provenance. `ASSET_MANIFEST.md` is not stale. |
| `--release` | Pushes to `release/**` and `hotfix/**`. PRs whose base is `release/**` or `hotfix/**` (the merge result is checked). | Everything in default mode, plus: every release-required asset is `approved` or `active`. A gated reference to a release-required unapproved asset is reported by name. An unknown app version fails. |

How this plays out:

| App version | `--release` with group A unapproved | `--release` with all group A approved |
|---|---|---|
| 1.2.0, 1.2.0.x | passes (nothing required) | passes |
| 1.2.1 | **fails** | passes |
| 1.2.2, 1.3, 2.0 | **fails** (inherits A) | passes, plus any later requirements |

The shipping safety rules apply at every version, including on a 1.2.0.x hotfix. Group B never appears
in UI code. Unapproved art is never bundled. Bypass patterns fail.

## Fail closed

Each of the following is an error in both modes, never a silent pass:

- no `MARKETING_VERSION`, or several different values
- an unparsable version (`1.2.x`, `$(VAR)`, `v1.2.1`, `1.2.1-beta`)
- `project.yml` is missing
- `CFBundleShortVersionString` is not `$(MARKETING_VERSION)`
- a group has no `required_from_version`, or has an invalid one
- group B has a non-null `required_from_version`
- an unknown or missing group, or an asset in an unknown group
- an unsupported `schema_version`, or a manifest that is not valid JSON or not a JSON object

## Runtime gate (unchanged)

`ArtCatalog.isDisplayable` draws an asset only when it is approved, its image is in the bundle, and it
is not group B. Anything else falls back to today's rendering (`ArtImage` / `ArtText` / `AvatarView`).
CI keeps every display path behind those renderers.

## Branch conventions

- A 1.2.0.x hotfix keeps `MARKETING_VERSION` below `1.2.1` and can use `release/**` or `hotfix/**`.
- The 1.2.1 release branch fails until the owner approves every group A master (O3). That is by design.
- Do not approve art in the manifest to get past the gate. An approval needs provenance in
  `ART_PROVENANCE.md`.
