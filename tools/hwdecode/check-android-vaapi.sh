#!/bin/sh
# Step 2 Android-side check: run from a host with adb connected to the PS4
# (Android TV for PS4 exposes authenticated network ADB).
#
#   tools/hwdecode/check-android-vaapi.sh [adb-serial-or-ip:port]
#
# Read-only: lists props, DRM nodes, VA-API vendor libraries and the
# registered Codec2 components. It changes nothing on the console.
set -u

ADB="adb"
[ $# -ge 1 ] && ADB="adb -s $1"

run() {
    echo "\$ $*"
    # shellcheck disable=SC2086
    $ADB shell "$@" 2>&1 || echo "(command failed)"
    echo
}

echo "=== Android VA-API / MediaCodec check ==="
echo "Adb: $ADB"
$ADB get-state >/dev/null 2>&1 || {
    echo "FAIL: adb cannot reach the device. Connect first, e.g.:"
    echo "  adb connect <PS4-IP>:5555"
    exit 1
}

run getprop media.sf.hwaccel
run getprop persist.ffmpeg.codec2.prefer
run getprop debug.ffmpeg-codec2.hwaccel.drm
run getprop persist.ffmpeg-codec2.pixel_format
run getprop debug.ffmpeg-codec2.rank
run ls -lZ /dev/dri
run ls -l /vendor/lib64/libva.so /vendor/lib64/dri/radeonsi_drv_video.so /vendor/lib/dri/radeonsi_drv_video.so
run dumpsys media.player
run settings get global stay_on_while_plugged_in

echo "What to look for:"
echo "  * media.sf.hwaccel = 1 and debug.ffmpeg-codec2.hwaccel.drm = 0"
echo "    (copy-back mode is correct on this gralloc)."
echo "  * /dev/dri/renderD128 exists (android-child.sh now creates it)."
echo "  * radeonsi_drv_video.so present in /vendor/lib64/dri (or lib/)."
echo "    Absent = the base image has no VA driver: c2.ffmpeg will log a"
echo "    VA-API init failure and fall back to software. That is safe but"
echo "    means no gain; see docs/HWDECODE.md 'Android VA libraries'."
echo "  * dumpsys lists c2.ffmpeg.h264.decoder (software fallback still"
echo "    registered, so apps keep working if VA-API init fails)."
echo
echo "Playback CPU test (on the console, per app):"
echo "  adb shell dumpsys cpuinfo | grep -iE 'kodi|spotify|jellyfin|plex|youtube'"
echo "  adb logcat -s Codec2* MediaCodec* | grep -iE 'vaapi|ffmpeg|hwaccel'"
