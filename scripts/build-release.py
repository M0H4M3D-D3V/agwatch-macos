#!/usr/bin/env python3
"""Builds release/agwatch-macos-VERSION.tar from the committed files.

The same commit always gives the same bytes, so GitHub can rebuild the file and
compare it with the one that was signed. Usage: build-release.py [REVISION]"""
import io, os, subprocess, sys, tarfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
FILES = ["CHANGELOG.md", "LICENSE", "README.md", "VERSION", "agwatch-macos", "config.example", "install.sh",
         "lib/collect.pl", "lib/menubar.js", "lib/panel.html", "lib/pricing.json"]    # nothing else ships
PROGRAMS = {"agwatch-macos", "install.sh"}


def build(read, out_dir):
    version = read("VERSION").decode().strip()
    path = os.path.join(out_dir, f"agwatch-macos-{version}.tar")
    os.makedirs(out_dir, exist_ok=True)
    with tarfile.open(path, "w", format=tarfile.USTAR_FORMAT) as tar:
        for name in FILES:
            data = read(name)
            info = tarfile.TarInfo(f"agwatch-macos-{version}/{name}")
            info.size, info.mode = len(data), 0o755 if name in PROGRAMS else 0o644    # no owner, no date
            tar.addfile(info, io.BytesIO(data))
    return path


if __name__ == "__main__":
    revision = sys.argv[1] if len(sys.argv) > 1 else "HEAD"
    git = lambda *a: subprocess.run(["git", "-C", ROOT, *a], check=True, capture_output=True).stdout
    path = build(lambda name: git("show", f"{revision}:{name}"), os.path.join(ROOT, "release"))
    print(os.path.relpath(path))
