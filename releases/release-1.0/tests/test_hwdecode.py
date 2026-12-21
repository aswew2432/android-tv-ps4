"""Check the gated Liverpool UVD hardware-decode integration stays safe.

Covers: kernel probe patch (gate + fail-soft markers, identical copies),
public firmware pin consistency, runtime snapshot diagnostics and DRM
node creation, manifest hashes, shell syntax, and CI guards. Runs fully
offline; it never downloads firmware or touches a console.
"""
from pathlib import Path
import hashlib
import json
import re
import subprocess

root = Path(__file__).resolve().parents[1]
repo = root.parents[1]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def check(condition, message):
    assert condition, message


# Kernel probe patch: present in both repo locations and identical.
patch_a = (repo / "patches" / "liverpool-uvd-probe.patch").read_text()
patch_b = (root / "kernel" / "liverpool-uvd-probe.patch").read_text()
check(patch_a == patch_b, "kernel UVD patch copies differ")
for needle in [
    "amdgpu.ps4_uvd=1",
    "ps4_uvd_firmware_present",
    "request_firmware_direct",
    "amdgpu/bonaire_uvd.bin",
    "continuing without UVD",
    "case CHIP_LIVERPOOL:",
]:
    check(needle in patch_a, f"kernel patch missing: {needle}")
added = [line for line in patch_a.splitlines() if line.startswith("+") and not line.startswith("+++")]
check(not any("case CHIP_GLADIUS" in line for line in added),
      "Gladius must not be enabled by the probe patch (unverified firmware)")
check(not any("liverpool_uvd.bin" in line for line in added),
      "probe must use public Bonaire firmware, not console-extracted firmware")

# Firmware pin: additions manifest and fetch script must agree.
additions = json.loads((root / "runtime-additions.json").read_text())["files"]
fw = additions["lib/firmware/amdgpu/bonaire_uvd.bin"]
fetch = (repo / "tools/hwdecode/fetch-firmware.sh").read_text()
m = re.search(r'EXPECTED_SHA256="([0-9a-f]{64})"', fetch)
check(m and m.group(1) == fw["sha256"], "firmware SHA256 pin mismatch fetch script vs runtime-additions.json")
check("git.kernel.org" in fetch and "linux-firmware" in fetch,
      "fetch script must use public linux-firmware")

# Runtime snapshot: DRM nodes + non-fatal UVD diagnostics.
child = (root / "runtime/opt/androidtv-ps4/android-child.sh").read_text()
check("/dev/dri/renderD128" in child and "/android/dev/dri" in child and "mknod" in child,
      "android-child.sh must create /dev/dri nodes for Android")
start = (root / "runtime/usr/sbin/androidtv-ps4-start").read_text()
autoboot = (root / "runtime/opt/androidtv-ps4/autoboot.sh").read_text()
check(start == autoboot, "androidtv-ps4-start and autoboot.sh must stay identical")
for needle in ["UVD probe firmware", "UVD probe parameter", "VA-API vendor libraries"]:
    check(needle in start, f"boot script missing UVD diagnostic: {needle}")
check("'Unsupported 32-bit graphics library'" in start,
      "existing fail-closed Mesa check must be preserved")

manifest = json.loads((root / "runtime/manifest.json").read_text())
for name, want in manifest["text_files"].items():
    got = sha((root / "runtime" / name).read_bytes())
    check(got == want, f"runtime manifest hash mismatch: {name}")

# Android codec props keep the known-good copy-back configuration.
vendor_prop = (root / "runtime/opt/androidtv-ps4/vendor-build.prop").read_text()
check("debug.ffmpeg-codec2.hwaccel.drm=0" in vendor_prop,
      "DRM-prime zero-copy must stay off (gralloc copy-back is the supported path)")
check("media.sf.hwaccel=1" in vendor_prop, "ffmpeg hwaccel property must stay on")

# Shell syntax for every hwdecode tool and the edited runtime scripts.
scripts = sorted((repo / "tools/hwdecode").glob("*.sh")) + [
    root / "runtime/opt/androidtv-ps4/android-child.sh",
    root / "runtime/usr/sbin/androidtv-ps4-start",
]
for script in scripts:
    subprocess.run(["sh", "-n", str(script)], check=True)

# CI guards: fail if no .pkg, release job alone may write contents.
workflow = repo / ".github/workflows/build.yml"
if workflow.exists():
    text = workflow.read_text()
    check("Android-TV-for-PS4.pkg" in text, "workflow must build the .pkg")
    check("no .pkg" in text or "test -f" in text, "workflow must fail when no .pkg is produced")
    check(text.count("contents: write") == 1,
          "only the release job may have contents: write")
    check("needs:" in text and "release:" in text, "workflow release job must depend on package job")
    # Release only when a verified .pkg exists, and never for a test build.
    check("needs.package.outputs.pkg_built == 'true'" in text,
          "release job must require the package job's pkg_built output")
    check("inputs.uvd_test != true" in text,
          "release job must refuse to publish a UVD test build")
    check("uvd_test:" in text, "workflow must expose the uvd_test dispatch input")
    # The only place that may enable the parameter is the gated test step.
    enable = [m for m in re.finditer(r"- name: Enable the UVD probe[^\n]*\n((?:        [^\n]*\n)+)", text)]
    check(len(enable) == 1, "exactly one test-enable step may exist")
    block = enable[0].group(1)
    check("inputs.uvd_test == true" in block,
          "the UVD test enablement step must be gated on the dispatch input")
    # Packaged runtime files must never carry the parameter as an assignment.
    for path in repo.glob("releases/release-1.0/runtime/**/*"):
        if not path.is_file():
            continue
        for line in path.read_text(errors="replace").splitlines():
            stripped = line.strip()
            if stripped.startswith("#"):
                continue
            check(not re.search(r"(append|bootargs|cmdline)[^#]*amdgpu\.ps4_uvd=1", stripped),
                  f"{path} assigns amdgpu.ps4_uvd=1 in packaged content")

print("PASS: UVD probe is gated (param + public firmware), fail-soft, manifest-consistent; "
      "Android keeps software fallback props; CI fails without a .pkg")
