#!/usr/bin/env python3
"""Assemble the repack-runtime --additions directory for CI/host builds.

repack-runtime.py needs every non-"drive" file in runtime-additions.json
to exist under the additions dir with the pinned SHA256. Most of those
files already ship inside the pinned base initramfs; this tool copies
them out of the extracted initramfs.cpio.xz so the additions dir is
complete, then the caller adds the public UVD firmware with
fetch-firmware.sh (which repack-runtime then verifies by hash too).

Usage:
  prepare-additions.py --assets build/extracted/uroot/assets \
                       --out build/additions
"""
from pathlib import Path
import argparse
import hashlib
import json
import lzma
import runpy
import sys

ROOT = Path(__file__).resolve().parents[2]
RELEASE = ROOT / "releases" / "release-1.0"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--assets", type=Path, required=True,
                   help="dir containing initramfs.cpio.xz (extracted PKG assets)")
    p.add_argument("--out", type=Path, required=True,
                   help="additions output dir (mirrors runtime-additions.json paths)")
    a = p.parse_args()

    api = runpy.run_path(str(RELEASE / "prepare-runtime.py"))
    raw = lzma.decompress((a.assets / "initramfs.cpio.xz").read_bytes())
    entries = api["unpack"](raw)

    additions = json.loads((RELEASE / "runtime-additions.json").read_text())["files"]
    # Drive files (MT7668 firmware/driver) ship in assets/mt7668-wifi.tar.gz,
    # not in the initramfs; repack-runtime rebuilds that tar from the
    # additions dir, so stage them here too.
    import tarfile
    drive_tar = a.assets / "mt7668-wifi.tar.gz"
    if drive_tar.exists():
        with tarfile.open(drive_tar, "r:gz") as tar:
            drive_data = {m.name: tar.extractfile(m).read()
                          for m in tar.getmembers() if m.isfile()}
        for name, item in sorted(additions.items()):
            if item.get("location") != "drive":
                continue
            if name not in drive_data:
                print(f"FAIL: drive addition {name} missing from mt7668-wifi.tar.gz",
                      file=sys.stderr)
                return 1
            data = drive_data[name]
            if sha(data) != item["sha256"]:
                print(f"FAIL: drive addition {name} hash mismatch", file=sys.stderr)
                return 1
            target = a.out / name
            target.parent.mkdir(parents=True, exist_ok=True)
            if not target.exists():
                target.write_bytes(data)
            print(f"copied from mt7668-wifi.tar.gz: {name}")
    else:
        print("FAIL: mt7668-wifi.tar.gz not in assets; cannot stage drive additions",
              file=sys.stderr)
        return 1

    missing = []
    for name, item in sorted(additions.items()):
        if item.get("location") == "drive":
            continue
        if name == "lib/firmware/amdgpu/bonaire_uvd.bin":
            # Fetched separately from linux-firmware by fetch-firmware.sh
            # (public AMD firmware). Never invent or extract it here.
            continue
        if name not in entries:
            missing.append(name)
            continue
        data = entries[name][1]
        if sha(data) != item["sha256"]:
            print(f"FAIL: {name} in base initramfs does not match runtime-additions.json",
                  file=sys.stderr)
            return 1
        target = a.out / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if not target.exists():
            target.write_bytes(data)
        print(f"copied from base initramfs: {name}")
    if missing:
        print("FAIL: additions not present in base initramfs:", file=sys.stderr)
        for name in missing:
            print(f"  {name}", file=sys.stderr)
        return 1

    fw = a.out / "lib/firmware/amdgpu/bonaire_uvd.bin"
    if fw.exists():
        want = additions["lib/firmware/amdgpu/bonaire_uvd.bin"]["sha256"]
        if sha(fw.read_bytes()) != want:
            print("FAIL: bonaire_uvd.bin hash mismatch - re-run fetch-firmware.sh",
                  file=sys.stderr)
            return 1
        print("UVD firmware present and hash-verified.")
    else:
        print("NOTE: bonaire_uvd.bin not fetched yet. Run:")
        print(f"  tools/hwdecode/fetch-firmware.sh {a.out}")
        print("The kernel UVD probe stays disabled without it (safe default).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
