#!/usr/bin/env python3
"""Writes NOTICES.txt, the licenses of the code in credit.wasm, from the crates' own files.

usage: notices.py <cargo metadata of the module's build, as JSON>
"""
import json
import pathlib
import sys

meta = json.load(sys.stdin if len(sys.argv) < 2 else open(sys.argv[1]))
packages = {p["id"]: p for p in meta["packages"]}
nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
macro = lambda p: any("proc-macro" in t["kind"] for t in p["targets"])
seen, todo = set(), [meta["resolve"]["root"]]
while todo:
    at = todo.pop()
    # What only builds the module, or tests it, is not in it.
    if at not in seen and not macro(packages[at]):
        seen.add(at)
        todo += [d["pkg"] for d in nodes[at]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]


def license_of(p):
    """The MIT text where there is a choice, else every text there is."""
    folder = pathlib.Path(p["manifest_path"]).parent
    while True:
        names = ("LICENSE", "LICENCE", "COPYING", "NOTICE", "UNLICENSE")
        files = sorted(f for f in folder.iterdir() if f.is_file() and f.name.upper().startswith(names))
        if files:
            break
        assert folder.parent != folder, f"{p['name']}: no license file"
        folder = folder.parent
    texts = [f.read_text().strip() for f in files]
    mit = [t for t in texts if "Permission is hereby granted, free of charge" in t]
    return "\n\n".join(mit[:1] if mit and " AND " not in (p["license"] or "") else texts)


OURS = {"credit", "credit-agent", "credit-host"}
by_text = {}
for p in sorted((packages[i] for i in seen), key=lambda p: (p["name"], p["version"])):
    if p["name"] not in OURS:
        by_text.setdefault(license_of(p), []).append(f"{p['name']}@{p['version']} ({p['license'] or 'MIT OR Apache-2.0'})")
parts = ["The credit agent, credit.wasm, holds the following third-party code, and Rust's standard library with the crates "
         "in it\n(dlmalloc, hashbrown and rustc-demangle; all MIT OR Apache-2.0, https://github.com/rust-lang/rust). Their "
         "licenses follow.\n"]
parts += ["\n".join(names) + f"\n\n{text}\n" for text, names in by_text.items()]
print(("\n" + "-" * 72 + "\n\n").join(parts), end="")
