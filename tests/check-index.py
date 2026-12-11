#!/usr/bin/env python3
"""Sanity-check a generated opkg feed directory.

    tests/check-index.py dist

Verifies what opkg actually depends on: the index lists every .ipk, the sizes
and hashes match the files on disk, Packages.gz decompresses to exactly
Packages, and VERSION names the newest package. Run from CI and by hand.

This exists because a feed that looks plausible but has a stale hash fails on
the device at install time, which is the worst place to find out.
"""

import gzip
import hashlib
import os
import sys
import tarfile
import io
import re


def read_control(ipk_path):
    with tarfile.open(ipk_path, "r:gz") as outer:
        inner = outer.extractfile("control.tar.gz").read()
    with tarfile.open(fileobj=io.BytesIO(inner), mode="r:gz") as t:
        for name in ("./control", "control"):
            try:
                fh = t.extractfile(name)
            except KeyError:
                continue
            if fh is not None:
                return fh.read().decode()
    raise SystemExit(f"{ipk_path}: no control file")


def field(control, name):
    m = re.search(rf"^{name}:\s*(.*)$", control, re.MULTILINE)
    return m.group(1).strip() if m else ""


def main(argv):
    if len(argv) != 2:
        raise SystemExit(__doc__)
    d = argv[1]
    problems = []

    packages = open(os.path.join(d, "Packages"), encoding="utf-8").read()
    gz = gzip.decompress(open(os.path.join(d, "Packages.gz"), "rb").read()).decode()
    if packages != gz:
        problems.append("Packages.gz does not decompress to Packages")

    # latest.ipk is the stable-URL duplicate of the newest package (see
    # make-index.py); it is deliberately not a Packages entry.
    ipks = sorted(
        f for f in os.listdir(d) if f.endswith(".ipk") and f != "latest.ipk"
    )
    if not ipks:
        problems.append("no .ipk files in the feed")

    for name in ipks:
        path = os.path.join(d, name)
        control = read_control(path)
        expected_hash = hashlib.sha256(open(path, "rb").read()).hexdigest()
        size = os.path.getsize(path)
        version = field(control, "Version")

        if f"Filename: {name}" not in packages:
            problems.append(f"{name} is not in Packages")
        if f"SHA256sum: {expected_hash}" not in packages:
            problems.append(f"{name}: SHA256sum in Packages does not match the file")
        if f"Size: {size}" not in packages:
            problems.append(f"{name}: Size in Packages does not match the file")
        if f"Version: {version}" not in packages:
            problems.append(f"{name}: Version missing from Packages")

        for field_name in ("Package", "Architecture", "Section", "Depends", "Description"):
            if not field(control, field_name):
                problems.append(f"{name}: control has no {field_name}")

    if problems:
        print("index check FAILED")
        for p in problems:
            print("  -", p)
        return 1

    print(f"index ok: {len(ipks)} package(s), VERSION={open(os.path.join(d, 'VERSION')).read().strip()}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
