#!/usr/bin/env python3
"""Function drift check for redefinitions of shared functions (release plan R4).

Compares pg_get_functiondef snapshots taken at the production head and after the
new migrations. Lists every changed / added / dropped function and FAILS when a
security or accounting guard that existed before disappears from a function
that still exists, e.g. a rate limit, an identity check, the support gate, the
economy sanitiser, session / plausibility checks, a runtime lock or an error code.

Usage: function_drift_check.py BEFORE.sql AFTER.sql [ALLOWLIST]
Snapshots: one '-- FN <schema>.<name>(<args>)' header per function (see
function_drift_check.sh). ALLOWLIST lines: '<function signature> <token>' for a
reviewed, intended removal.
"""
import re
import sys

GUARDS = [
    r"private\.check_rate\(", r"private\.require_uid\(\)", r"private\.support_require\(",
    r"private\.sanitize_economy\(", r"private\.consume_session\(", r"private\.check_plausibility\(",
    r"private\.economy_runtime_share", r"private\.require_active_economy\(", r"private\.profile_identity\(",
    r"private\.are_friends\(", r"pg_advisory_xact_lock\(", r"for update", r"for share",
    r"owned_by_other_account", r"revoked_at is not null", r"fulfillment_hold", r"private\.fail\('[a-z_]+'\)",
]


def load(path):
    text = open(path, encoding="utf-8").read()
    out = {}
    for block in re.split(r"(?m)^-- FN ", text)[1:]:
        head, _, body = block.partition("\n")
        out[head.strip()] = body
    return out


def tokens(body):
    found = set()
    for g in GUARDS:
        for m in re.finditer(g, body, flags=re.I):
            found.add(m.group(0).lower())
    return found


def main():
    before, after = load(sys.argv[1]), load(sys.argv[2])
    allow = set()
    if len(sys.argv) > 3:
        for line in open(sys.argv[3], encoding="utf-8"):
            line = line.strip()
            if line and not line.startswith("#"):
                allow.add(line)
    changed = sorted(k for k in before.keys() & after.keys() if before[k] != after[k])
    added = sorted(after.keys() - before.keys())
    dropped = sorted(before.keys() - after.keys())
    failures = []
    for k in changed:
        lost = tokens(before[k]) - tokens(after[k])
        for t in sorted(lost):
            if f"{k} {t}" not in allow:
                failures.append(f"{k}: lost guard {t}")
    # A function re-created with a new signature (e.g. an added p_environment)
    # is compared with its old body by name.
    def name(sig):
        return sig.split("(", 1)[0]
    for k in dropped:
        successors = [a for a in added if name(a) == name(k)]
        for a in successors:
            lost = tokens(before[k]) - tokens(after[a])
            for t in sorted(lost):
                if f"{k} {t}" not in allow:
                    failures.append(f"{k} -> {a}: lost guard {t}")
    print(f"changed: {len(changed)}  added: {len(added)}  dropped: {len(dropped)}")
    for k in changed:
        print(f"  ~ {k}")
    for k in dropped:
        print(f"  - {k}")
    for k in added:
        print(f"  + {k}")
    if failures:
        print("\nFAIL: guards removed without an allowlist entry:")
        for f in failures:
            print("  " + f)
        sys.exit(1)
    print("\nPASS: no guard was removed from a redefined function")


if __name__ == "__main__":
    main()
