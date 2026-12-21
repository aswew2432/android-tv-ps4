#!/bin/sh
# Step 1 proof test: hardware video decode OUTSIDE Android, on plain PS4 Linux.
#
# Run this in a normal PS4 Linux shell (Strawberry desktop/SSH, or the
# Linux host of this project before Android starts). It never touches
# Android, storage layout, or PS4 game data. It only reads dmesg/sysfs,
# lists /dev/dri, runs vainfo, and decodes one generated test clip with
# ffmpeg VA-API, comparing frame hashes against software decode.
#
# Usage: check-hwdecode.sh [CLIP] [REPORT]
#   CLIP    H.264 file to test (default: generate a 1080p test clip)
#   REPORT  report file (default: ./hwdecode-report.txt next to the clip)
#
# Exit codes: 0 = VA-API decode verified frame-exact
#             2 = no UVD IP block in kernel
#             3 = UVD firmware missing/rejected
#             4 = no VA-API driver / no render node
#             5 = VA-API decode error or frame mismatch
#             6 = missing tool (ffmpeg/vainfo/time)
set -u
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

CLIP="${1:-}"
REPORT="${2:-}"
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

say() { printf '%s\n' "$*" | tee -a "$REPORT"; }
die() {
    code="$1"; shift
    say "VERDICT: FAIL ($code) $*"
    say "See docs/HWDECODE.md for the decision tree."
    exit "$code"
}

[ -n "$REPORT" ] || REPORT="./hwdecode-report.txt"
: > "$REPORT"
say "=== PS4 hardware decode check (Step 1, outside Android) ==="
say "Date: $(date -u '+%Y-%m-%d %H:%M UTC' 2>/dev/null || echo unknown)"
say "Kernel: $(uname -r 2>/dev/null || echo unknown)"
say "Cmdline UVD param: $(grep -o 'amdgpu.ps4_uvd=[^ ]*' /proc/cmdline 2>/dev/null || echo '(absent - disabled)')"

for tool in ffmpeg timeout; do
    command -v "$tool" >/dev/null 2>&1 || die 6 "missing tool: $tool"
done
command -v vainfo >/dev/null 2>&1 || say "NOTE: vainfo not installed (apt install vainfo) - continuing with ffmpeg only."

say ""
say "--- Kernel IP blocks (look for <uvd_v4_2>) ---"
dmesg 2>/dev/null | grep -i 'detected ip block' | tee -a "$REPORT" || say "(no dmesg access - rerun with sudo/root)"
if dmesg 2>/dev/null | grep -qi 'uvd'; then
    dmesg 2>/dev/null | grep -i 'uvd' | tee -a "$REPORT"
else
    die 2 "kernel never initialised a UVD block. Stock kernels stop here on purpose: the full fix is the gated test kernel (patches/liverpool-uvd-probe.patch + amdgpu.ps4_uvd=1). Stock Strawberry 7.3.x is a separate evaluation (docs/HWDECODE.md)."
fi

say ""
say "--- UVD firmware ---"
fw_found=""
for d in /lib/firmware/amdgpu /run/androidtv-ps4/firmware/amdgpu ./firmware/amdgpu; do
    for f in "$d"/*uvd*.bin; do
        [ -e "$f" ] || continue
        fw_found="$fw_found $f"
        say "found: $f ($(wc -c < "$f" | tr -d ' ') bytes, sha256 $(sha256sum "$f" 2>/dev/null | cut -d ' ' -f1))"
    done
done
[ -n "$fw_found" ] || die 3 "no *uvd*.bin firmware in /lib/firmware/amdgpu. Fetch the public file with tools/hwdecode/fetch-firmware.sh (bonaire_uvd.bin). If that firmware is rejected by Liverpool, STOP and read the decision tree in docs/HWDECODE.md - do not hunt for Sony firmware."
dmesg 2>/dev/null | grep -iE 'uvd.*firmware|found uvd' | tee -a "$REPORT" || true
if dmesg 2>/dev/null | grep -qiE "Can't validate firmware.*uvd|uvd.*fail|uvd.*error"; then
    die 3 "kernel rejected the UVD firmware (see dmesg lines above). Public firmware path ends here; see docs/HWDECODE.md."
fi

say ""
say "--- DRM nodes ---"
ls -l /dev/dri/ 2>&1 | tee -a "$REPORT"
RENDER=""
for n in /dev/dri/renderD*; do
    [ -e "$n" ] || continue
    RENDER="$n"
    break
done
[ -n "$RENDER" ] || die 4 "no /dev/dri/renderD* node - VA-API has nothing to open."

say ""
say "--- vainfo (LIBVA_DRIVER_NAME=radeonsi) ---"
if command -v vainfo >/dev/null 2>&1; then
    if LIBVA_DRIVER_NAME=radeonsi vainfo --display drm --device "$RENDER" > "$WORKDIR/vainfo.txt" 2>&1; then
        cat "$WORKDIR/vainfo.txt" | tee -a "$REPORT"
        grep -q 'VAEntrypointVLD' "$WORKDIR/vainfo.txt" || die 4 "vainfo shows no VLD (decode) entrypoints - Mesa radeonsi VA driver missing or UVD not exposed."
        grep -iE 'H264|AVC' "$WORKDIR/vainfo.txt" | tee -a "$REPORT" || die 4 "vainfo lists no H.264 decode profile."
    else
        cat "$WORKDIR/vainfo.txt" | tee -a "$REPORT"
        die 4 "vainfo failed to initialise the radeonsi VA driver (libs-missing is fine on stock PS4 Linux: install mesa-libva/vainfo, or copy the CI mesa-vaapi artifact)."
    fi
else
    say "(skipped - vainfo not installed)"
fi

say ""
say "--- Test clip ---"
if [ -z "$CLIP" ]; then
    CLIP="$WORKDIR/test-1080p-h264.mkv"
    say "Generating 5s 1080p H.264 test clip (testsrc2, libx264 veryfast)..."
    ffmpeg -hide_banner -loglevel error -y \
        -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=5" \
        -c:v libx264 -preset veryfast -crf 18 -pix_fmt yuv420p "$CLIP" \
        || die 6 "could not generate test clip (libx264 missing?)"
fi
[ -f "$CLIP" ] || die 6 "clip not found: $CLIP"
say "Clip: $CLIP"
ffprobe -hide_banner -loglevel error -select_streams v:0 \
    -show_entries stream=codec_name,width,height,r_frame_rate,profile \
    -of default=noprint_wrappers=1 "$CLIP" 2>&1 | tee -a "$REPORT" || true

say ""
say "--- Software decode baseline (CPU/time) ---"
sw_start=$(date +%s%N)
timeout 600 ffmpeg -hide_banner -loglevel error -i "$CLIP" \
    -vf "select='eq(pict_type,I)+eq(pict_type,P)+eq(pict_type,B)',framehash" \
    -f framemd5 "$WORKDIR/sw.md5" 2>"$WORKDIR/sw.err" \
    || { cat "$WORKDIR/sw.err" | tee -a "$REPORT"; die 5 "software decode failed - clip or ffmpeg problem, not a GPU result."; }
sw_ms=$(( ($(date +%s%N) - sw_start) / 1000000 ))
sw_frames=$(grep -c '^0,' "$WORKDIR/sw.md5" || true)
say "software: $sw_frames frames in ${sw_ms} ms"

say ""
say "--- VA-API hardware decode (same clip) ---"
hw_start=$(date +%s%N)
if ! timeout 600 ffmpeg -hide_banner -loglevel info \
        -hwaccel vaapi -hwaccel_device "$RENDER" -hwaccel_output_format nv12 \
        -i "$CLIP" \
        -vf "hwdownload,format=nv12,select='eq(pict_type,I)+eq(pict_type,P)+eq(pict_type,B)',framehash" \
        -f framemd5 "$WORKDIR/hw.md5" 2>"$WORKDIR/hw.log"; then
    say "ffmpeg VA-API decode failed:"
    tail -n 30 "$WORKDIR/hw.log" | tee -a "$REPORT"
    die 5 "ffmpeg -hwaccel vaapi exited non-zero (see log above). Check for radeonsi_drv_video.so (libva-mesa-driver) and LIBVA_DRIVER_NAME=radeonsi."
fi
hw_ms=$(( ($(date +%s%N) - hw_start) / 1000000 ))
hw_frames=$(grep -c '^0,' "$WORKDIR/hw.md5" || true)
say "vaapi: $hw_frames frames in ${hw_ms} ms"
grep -i 'vaapi\|hardware' "$WORKDIR/hw.log" | head -n 5 | tee -a "$REPORT" || true

say ""
say "--- Frame-exact comparison ---"
# framemd5 lines: stream, dts, pts, time, size, hash. Compare dts+pts+size+hash.
awk -F, '/^0,/{print $2","$3","$5","$6}' "$WORKDIR/sw.md5" > "$WORKDIR/sw.frames"
awk -F, '/^0,/{print $2","$3","$5","$6}' "$WORKDIR/hw.md5" > "$WORKDIR/hw.frames"
if [ "$sw_frames" != "$hw_frames" ]; then
    say "frame count differs: software=$sw_frames vaapi=$hw_frames"
    die 5 "different frame counts"
fi
if cmp -s "$WORKDIR/sw.frames" "$WORKDIR/hw.frames"; then
    say "PASS: all $hw_frames frames byte-identical between VA-API decode and software decode."
else
    say "mismatching frames (first differences):"
    diff "$WORKDIR/sw.frames" "$WORKDIR/hw.frames" | head -n 20 | tee -a "$REPORT"
    die 5 "VA-API output differs from software reference"
fi

say ""
say "CPU comparison (wall clock, same clip, includes conversion overhead):"
say "  software decode: ${sw_ms} ms"
say "  VA-API decode:   ${hw_ms} ms"
if [ "$sw_ms" -gt 0 ] && [ "$hw_ms" -gt 0 ]; then
    say "  speedup: $(awk "BEGIN{printf \"%.2f\", $sw_ms/$hw_ms}")x wall clock"
fi
say "For a cleaner CPU figure rerun under /usr/bin/time -v on both paths"
say "with -threads 1; the frame-exact result above is the hardware proof."
say ""
say "VERDICT: PASS - Liverpool UVD decodes H.264 through VA-API on this kernel."
say "Next: Android integration checklist in docs/HWDECODE.md (Step 2)."
exit 0
