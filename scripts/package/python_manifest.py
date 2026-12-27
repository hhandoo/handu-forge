#!/usr/bin/env python3
"""Seal the Python runtime of a release bundle (ADR-0065).

    python_manifest.py <python-folder> <platform> [--python X.Y.Z]
    python_manifest.py --check <python-folder>

Run by bundle_python.sh when the runtime is complete. It

1. writes the EXTERNALLY-MANAGED marker (PEP 668) beside the standard
   library, so that pip refuses to change this Python, also in a terminal;
2. writes hds-manifest.json: size and SHA-256 of every file, and the target
   of every link. crates/kernel/src/integrity.rs compares the folder with it;
3. takes away the write permission of every file. Folders keep theirs, so
   their owner can still remove the runtime.

`--check` compares the folder with its manifest and looks for the marker and
for writable files; it changes nothing and exits with 1 when something is
wrong.

The version comes from the Python that runs this when that is the runtime
itself; otherwise give it with --python. Standard library only.
"""

import argparse
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

MANIFEST = "hds-manifest.json"
MARKER = "EXTERNALLY-MANAGED"
MARKER_TEXT = """\
[externally-managed]
Error=This Python belongs to handuFORGE and is not changed.
 Create an environment in handuFORGE (Python) and install there.
"""


def fail(message):
    raise SystemExit(f"python_manifest: {message}")


def entries(root):
    """The files and links below root, by path relative to it with '/'."""
    files, links = {}, {}
    for folder, dirs, names in os.walk(root, onerror=lambda e: fail(e)):
        for name in names + [d for d in dirs if os.path.islink(os.path.join(folder, d))]:
            path = Path(folder, name)
            rel = path.relative_to(root).as_posix()
            if rel == MANIFEST:
                continue
            if any(ord(c) < 32 for c in rel) or not rel.isprintable():
                fail(f"unexpected file name {rel!r}")
            if path.is_symlink():
                links[rel] = os.readlink(path)
            elif path.is_file():
                with open(path, "rb") as f:
                    files[rel] = [path.stat().st_size, hashlib.file_digest(f, "sha256").hexdigest()]
            else:
                fail(f"{rel} is neither a file nor a link")
    return files, links


def in_order(table):
    return dict(sorted(table.items(), key=lambda kv: kv[0].encode()))


def identity(files, links):
    """The same as Manifest::computed_id in integrity.rs."""
    h = hashlib.sha256()
    for path, (size, sha) in in_order(files).items():
        h.update(f"file\t{path}\t{size}\t{sha}\n".encode())
    for path, to in in_order(links).items():
        h.update(f"link\t{path}\t{to}\n".encode())
    return h.hexdigest()


def replace(path, text):
    """Write a file that may exist without write permission."""
    part = path.with_name(path.name + ".part")
    part.write_text(text, encoding="utf-8", newline="\n")
    os.replace(part, path)


def standard_library(root):
    found = [p.parent for p in [*root.glob("lib/python3.*/os.py"), *root.glob("Lib/os.py")]]
    if len(found) != 1:
        fail(f"{root} holds {len(found)} standard libraries, not one")
    return found[0]


def writable(root):
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            mode = os.lstat(path).st_mode
            if stat.S_ISREG(mode) and mode & 0o222:
                yield path, mode


def seal(root, platform, version):
    if version is None:
        if not os.path.samefile(sys.base_prefix, root):
            fail("give the runtime's version with --python, or run this with the runtime itself")
        version = "%d.%d.%d" % sys.version_info[:3]
    replace(standard_library(root) / MARKER, MARKER_TEXT)
    files, links = entries(root)
    manifest = {
        "schema": 1,
        "id": identity(files, links),
        "python": version,
        "platform": platform,
        "files": in_order(files),
        "links": in_order(links),
    }
    replace(root / MANIFEST, json.dumps(manifest, ensure_ascii=False, separators=(",", ":")) + "\n")
    for path, mode in writable(root):
        os.chmod(path, stat.S_IMODE(mode) & ~0o222)
    print(f"sealed Python {version} ({platform}): {len(files)} files, {len(links)} links, id {manifest['id']}")


def check(root):
    try:
        manifest = json.loads((root / MANIFEST).read_text(encoding="utf-8"))
        expected = {**manifest["files"], **manifest["links"]}
        if manifest["schema"] != 1 or manifest["id"] != identity(manifest["files"], manifest["links"]):
            fail(f"{MANIFEST} is damaged")
    except (OSError, ValueError, KeyError, TypeError) as e:
        fail(f"{MANIFEST} cannot be read: {e}")
    files, links = entries(root)
    found = {**files, **links}
    wrong = [f"missing: {p}" for p in expected if p not in found]
    wrong += [f"changed: {p}" for p in expected if p in found and found[p] != expected[p]]
    wrong += [f"added: {p}" for p in found if p not in expected]
    wrong += [f"writable: {os.path.relpath(p, root)}" for p, _ in writable(root)]
    if not (standard_library(root) / MARKER).is_file():
        wrong.append(f"no {MARKER} marker")
    if wrong:
        fail("\n  ".join([f"{len(wrong)} differences", *sorted(wrong)[:20]]))
    print(f"unchanged since packaging: {len(files)} files, {len(links)} links, id {manifest['id']}")


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("folder", type=Path)
    p.add_argument("platform", nargs="?")
    p.add_argument("--python", metavar="X.Y.Z")
    p.add_argument("--check", action="store_true")
    a = p.parse_args()
    root = a.folder.resolve()
    if not root.is_dir():
        fail(f"no folder {root}")
    if a.check:
        check(root)
    elif a.platform:
        seal(root, a.platform, a.python)
    else:
        p.error("name the platform")


if __name__ == "__main__":
    main()
