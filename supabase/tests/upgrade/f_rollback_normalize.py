"""Normalises recorded REST answers so that answers of different test accounts compare equal.

Usage: f_rollback_normalize.py <stage dir> <stage tag>
Prints one line per step: name, HTTP status, JSON with ids, times, random codes
and the stage tag masked. Keys, types, nulls and all other values stay.
"""
import json, pathlib, re, sys

UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
TIME = re.compile(r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(\.\d+)?([+-]\d\d(:?\d\d)?|Z)?")
CODES = {"friend_code", "duel_code", "code"}
root, tag = pathlib.Path(sys.argv[1]), sys.argv[2]


def mask(v, key=None):
    if isinstance(v, dict):
        return {k: mask(x, k) for k, x in sorted(v.items())}
    if isinstance(v, list):
        return [mask(x) for x in v]
    if isinstance(v, str):
        if key in CODES and v:
            return "<code>"
        return TIME.sub("<time>", UUID.sub("<uuid>", v)).replace(tag, "<tag>")
    return v


for f in sorted(root.glob("*.out")):
    body, _, status = f.read_text().rpartition("\n")
    value = mask(json.loads(body)) if body.strip() else None
    print(f.stem, status, json.dumps(value, sort_keys=True, ensure_ascii=False))
