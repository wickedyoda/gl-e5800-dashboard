#!/usr/bin/env python3
"""Generate an opkg feed index from a directory of .ipk files.

    make-index.py <dir> [--base-url URL]

Writes, next to the packages:
  Packages        opkg's index (one stanza per .ipk)
  Packages.gz     the stdout-free/gzip form opkg actually fetches
  VERSION         the newest version, as plain text (install-router.sh reads it)
  latest.ipk      a copy of the newest package, for a stable download URL
  latest.ipk.sha256

Why this exists: opkg needs a Packages index to install by name, and a feed is
what turns "download a file, upload it in LuCI" into `opkg install` and
`opkg upgrade`. Everything the index needs is already inside each .ipk's
control file, so this reads the real artefact rather than trusting a directory
listing.

The output is deterministic (sorted, fixed gzip mtime) so re-running it on an
unchanged directory produces byte-identical files and does not create empty
commits in the feed branch.
"""

import argparse
import gzip
import hashlib
import io
import os
import re
import shutil
import sys
import tarfile

IPK_GLOB = ".ipk"
LATEST_IPK = "latest.ipk"


def read_control(ipk_path):
    """An .ipk is a gzip'd tar containing control.tar.gz, which contains
    ./control. Two nested archive reads, no `ar`, matching build.sh."""
    with tarfile.open(ipk_path, "r:gz") as outer:
        member = outer.extractfile("control.tar.gz")
        if member is None:
            raise SystemExit(f"{ipk_path}: no control.tar.gz in outer archive")
        blob = member.read()
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as inner:
        for name in ("./control", "control"):
            try:
                fh = inner.extractfile(name)
            except KeyError:
                continue
            if fh is not None:
                return fh.read().decode("utf-8")
    raise SystemExit(f"{ipk_path}: no control file inside control.tar.gz")


def field(control, name):
    m = re.search(rf"^{re.escape(name)}:\s*(.*)$", control, re.MULTILINE)
    return m.group(1).strip() if m else ""


def version_tuple(version):
    """Numeric compare per dot-separated component, ignoring any suffix, so
    3.10.0 sorts above 3.9.1 (plain string sort gets this wrong)."""
    parts = []
    for chunk in re.split(r"[.\-+]", version):
        m = re.match(r"^(\d+)", chunk)
        parts.append(int(m.group(1)) if m else 0)
    return tuple(parts)


def stanza(control, filename, size, sha256):
    """Keep the package's own fields (Package, Version, Depends, Description...)
    and add the three opkg needs to find and verify the file. Injecting rather
    than re-rendering keeps multi-line Description continuations intact."""
    lines = control.rstrip("\n").split("\n")
    extra = [f"Filename: {filename}", f"Size: {size}", f"SHA256sum: {sha256}"]
    out = [lines[0]] + extra + lines[1:]
    return "\n".join(out) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("directory", help="directory containing .ipk files")
    ap.add_argument("--base-url", default=None,
                    help="optional URL prefix recorded for humans (opkg ignores relative Filename paths)")
    args = ap.parse_args(argv)

    directory = os.path.abspath(args.directory)
    if not os.path.isdir(directory):
        raise SystemExit(f"not a directory: {directory}")

    # latest.ipk is our own stable-URL copy of the newest package, not a
    # package in its own right; indexing it would list the same version twice.
    ipks = sorted(
        f for f in os.listdir(directory)
        if f.endswith(IPK_GLOB) and f != LATEST_IPK
    )
    if not ipks:
        raise SystemExit(f"no .ipk files in {directory}")

    entries = []
    for name in ipks:
        path = os.path.join(directory, name)
        control = read_control(path)
        with open(path, "rb") as fh:
            data = fh.read()
        entries.append({
            "name": name,
            "control": control,
            "package": field(control, "Package") or name.rsplit("_", 2)[0],
            "version": field(control, "Version"),
            "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        })

    entries.sort(key=lambda e: (e["package"], version_tuple(e["version"]), e["name"]), reverse=True)

    body = ""
    if args.base_url:
        body += f"# feed: {args.base_url}\n"
    for e in entries:
        body += stanza(e["control"], e["name"], e["size"], e["sha256"]) + "\n"

    with open(os.path.join(directory, "Packages"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(body)

    # mtime=0 keeps the gzip header stable; opkg does not care, git does.
    with open(os.path.join(directory, "Packages.gz"), "wb") as fh:
        with gzip.GzipFile(fileobj=fh, mode="wb", mtime=0) as gz:
            gz.write(body.encode("utf-8"))

    newest = max(entries, key=lambda e: version_tuple(e["version"]))
    with open(os.path.join(directory, "VERSION"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(newest["version"] + "\n")

    # A stable filename means other scripts (or a README one-liner) never have
    # to parse the version out of the API first.
    shutil.copyfile(os.path.join(directory, newest["name"]),
                    os.path.join(directory, LATEST_IPK))
    with open(os.path.join(directory, "latest.ipk.sha256"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(f"{newest['sha256']}  latest.ipk\n")

    print(f"indexed {len(entries)} package(s) in {directory}")
    print(f"latest: {newest['package']} {newest['version']} ({newest['size']} bytes)")
    for e in entries:
        print(f"  {e['name']:45s} {e['version']:10s} {e['sha256'][:12]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
