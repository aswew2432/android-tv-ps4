#!/bin/sh
# Fetch the PUBLIC amdgpu/bonaire_uvd.bin firmware from linux-firmware.
#
# This is AMD's redistributable firmware (LICENCE.amdgpu in linux-firmware).
# It is NOT Sony firmware and contains no keys. No other firmware is
# downloaded by this script, ever.
#
# Usage: fetch-firmware.sh DESTDIR
# DESTDIR/lib/firmware/amdgpu/bonaire_uvd.bin is written and verified.
# Re-running with the file already present only re-verifies it.
set -eu

EXPECTED_SHA256="30eed8d680321bdc6213409a4a882442049b2a559eadb9ee2554d53b0cfb96c9"
EXPECTED_SIZE="232752"
URL="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/amdgpu/bonaire_uvd.bin"
FILE_NAME="bonaire_uvd.bin"

dest="${1:?usage: fetch-firmware.sh DESTDIR}"
target_dir="$dest/lib/firmware/amdgpu"
target="$target_dir/$FILE_NAME"
mkdir -p "$target_dir"

verify() {
    size=$(wc -c < "$target" | tr -d ' ')
    [ "$size" = "$EXPECTED_SIZE" ] || {
        echo "FAIL: $FILE_NAME size $size != $EXPECTED_SIZE" >&2
        exit 1
    }
    if command -v sha256sum >/dev/null 2>&1; then
        actual=$(sha256sum "$target" | cut -d ' ' -f 1)
    else
        actual=$(shasum -a 256 "$target" | cut -d ' ' -f 1)
    fi
    [ "$actual" = "$EXPECTED_SHA256" ] || {
        echo "FAIL: $FILE_NAME sha256 $actual != $EXPECTED_SHA256" >&2
        echo "The upstream file changed. Do not install it blindly:" >&2
        echo "review it, then update the pin in this script and in" >&2
        echo "releases/release-1.0/runtime-additions.json together." >&2
        exit 1
    }
    echo "OK: $target (size $size, sha256 $actual)"
}

if [ -f "$target" ]; then
    echo "Present already, verifying:"
    verify
    exit 0
fi

tmp="$target.tmp.$$"
trap 'rm -f "$tmp"' EXIT
echo "Downloading public linux-firmware file:"
echo "  $URL"
if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$tmp" "$URL"
elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$tmp" "$URL"
else
    echo "FAIL: need curl or wget" >&2
    exit 1
fi
mv "$tmp" "$target"
trap - EXIT
verify
echo "Licence: linux-firmware LICENCE.amdgpu (AMD redistributable firmware)."
