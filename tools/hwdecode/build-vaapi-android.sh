#!/bin/sh
# Best-effort attempt: build Android (Bionic) VA-API libraries for x86_64:
#   libva.so (from AOSP external/libva) + Mesa radeonsi_drv_video.so
# for the pinned Mesa version (24.0.8 in CI).
#
# Usage: build-vaapi-android.sh MESA_DIR LIBVA_DIR OUT_DIR
# Requires ANDROID_NDK_HOME (NDK r26 layout) and meson/ninja on the host.
#
# This is deliberately non-gating in CI (mesa-vaapi-android job is
# continue-on-error): whether the BRTDTV base image already ships these
# libraries must be inventoried on a console first (docs/HWDECODE.md
# Step 2.3). NEVER install glibc-built libraries into Android.
set -u

MESA_DIR="${1:?usage: build-vaapi-android.sh MESA_DIR LIBVA_DIR OUT_DIR}"
LIBVA_DIR="${2:?usage: build-vaapi-android.sh MESA_DIR LIBVA_DIR OUT_DIR}"
OUT_DIR="${3:?usage: build-vaapi-android.sh MESA_DIR LIBVA_DIR OUT_DIR}"
API="${ANDROID_API:-33}"
TOOLCHAIN="${ANDROID_NDK_HOME:?set ANDROID_NDK_HOME to the NDK dir}/toolchains/llvm/prebuilt/linux-x86_64"
SYSROOT="$TOOLCHAIN/sysroot"
CLANG="$TOOLCHAIN/bin/x86_64-linux-android${API}-clang"
[ -x "$CLANG" ] || { echo "FAIL: NDK clang not found at $CLANG"; exit 1; }

mkdir -p "$OUT_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/android-x86_64.cross" <<EOF
[binaries]
c = '$TOOLCHAIN/bin/x86_64-linux-android${API}-clang'
cpp = '$TOOLCHAIN/bin/x86_64-linux-android${API}-clang++'
ar = '$TOOLCHAIN/bin/llvm-ar'
strip = '$TOOLCHAIN/bin/llvm-strip'
pkg-config = 'pkg-config'

[host_machine]
system = 'android'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'

[properties]
needs_exe_wrapper = true
sys_root = '$SYSROOT'
EOF

echo "=== Building AOSP libva for android x86_64 (api $API) ==="
LIBVA_PREFIX="$WORK/libva-install"
mkdir -p "$LIBVA_PREFIX"
if [ -f "$LIBVA_DIR/Android.mk" ]; then
    echo "Found Android.mk; building with ndk-build."
    mkdir -p "$WORK/libva-obj"
    (cd "$LIBVA_DIR" && "$ANDROID_NDK_HOME/ndk-build" \
        NDK_PROJECT_PATH=. APP_BUILD_SCRIPT=Android.mk \
        APP_ABI=x86_64 APP_PLATFORM="android-$API" \
        NDK_OUT="$WORK/libva-obj" NDK_LIBS_OUT="$LIBVA_PREFIX/lib" \
        -j"$(nproc)") || { echo "FAIL: ndk-build libva failed"; exit 1; }
    # Stage headers + lib into a prefix pkg-config can find.
    mkdir -p "$LIBVA_PREFIX/include" "$LIBVA_PREFIX/lib/pkgconfig"
    cp -r "$LIBVA_DIR"/*.h "$LIBVA_PREFIX/include/" 2>/dev/null || true
    find "$LIBVA_DIR" -name 'va.h' -exec dirname {} \; | head -1 > "$WORK/vah"
    cp "$(cat "$WORK/vah")"/*.h "$LIBVA_PREFIX/include/" 2>/dev/null || true
    printf 'Name: libva\nVersion: 2.17.0\nLibs: -L${libdir} -lva\nCflags: -I${includedir}\n' \
        > "$LIBVA_PREFIX/lib/pkgconfig/libva.pc"
    sed -i "s|\\\${libdir}|$LIBVA_PREFIX/lib|; s|\\\${includedir}|$LIBVA_PREFIX/include|" \
        "$LIBVA_PREFIX/lib/pkgconfig/libva.pc"
    sed -i "1i prefix=$LIBVA_PREFIX\nexec_prefix=\${prefix}\nlibdir=\${prefix}/lib\nincludedir=\${prefix}/include" \
        "$LIBVA_PREFIX/lib/pkgconfig/libva.pc"
elif [ -f "$LIBVA_DIR/meson.build" ]; then
    echo "Found meson.build; building libva with meson (android platform support varies by AOSP branch)."
    meson setup "$WORK/libva-build" "$LIBVA_DIR" \
        --cross-file "$WORK/android-x86_64.cross" \
        --prefix "$LIBVA_PREFIX" \
        -Dwith_glx=no -Dwith_x11=no -Dwith_wayland=no \
        || { echo "FAIL: libva meson setup failed (this AOSP branch may lack standalone Android meson support)"; exit 1; }
    ninja -C "$WORK/libva-build" || { echo "FAIL: libva build failed"; exit 1; }
    ninja -C "$WORK/libva-build" install || { echo "FAIL: libva install failed"; exit 1; }
else
    echo "FAIL: AOSP libva has neither Android.mk nor meson.build; cannot build standalone."
    exit 1
fi
find "$LIBVA_PREFIX" -name 'libva.so' | head -3
find "$LIBVA_PREFIX" -name 'libva.so' -exec cp {} "$OUT_DIR/" \; || { echo "FAIL: libva.so not produced"; exit 1; }

echo "=== Building Mesa radeonsi VA driver for android x86_64 ==="
export PKG_CONFIG_PATH="$LIBVA_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
cat >> "$WORK/android-x86_64.cross" <<EOF

[built-in options]
EOF
CODECS="h264dec,mpeg2dec,mpeg4dec,vc1dec,vp9dec,jpegdec"
if ! meson setup "$WORK/mesa-build" "$MESA_DIR" \
    --cross-file "$WORK/android-x86_64.cross" \
    --prefix "$WORK/mesa-install" \
    -Dplatforms=android \
    -Dgallium-drivers=radeonsi \
    -Dgallium-va=enabled \
    -Dvideo-codecs="$CODECS" \
    -Dvulkan-drivers= \
    -Dopengl=false -Dgbm=disabled -Degl=disabled -Dglx=disabled \
    -Dgles1=disabled -Dgles2=disabled \
    -Dglvnd=false -Dlibunwind=false; then
    echo "meson setup with -Dgallium-va failed; retrying without it (Mesa 24.0.8 may lack the option)"
    rm -rf "$WORK/mesa-build"
    meson setup "$WORK/mesa-build" "$MESA_DIR" \
        --cross-file "$WORK/android-x86_64.cross" \
        --prefix "$WORK/mesa-install" \
        -Dplatforms=android \
        -Dgallium-drivers=radeonsi \
        -Dvideo-codecs="$CODECS" \
        -Dvulkan-drivers= \
        -Dopengl=false -Dgbm=disabled -Degl=disabled -Dglx=disabled \
        -Dgles1=disabled -Dgles2=disabled \
        -Dglvnd=false -Dlibunwind=false \
        || { echo "FAIL: Mesa android meson setup failed both ways (see log above)"; exit 1; }
fi
ninja -C "$WORK/mesa-build" || { echo "FAIL: Mesa android build failed"; exit 1; }
find "$WORK/mesa-build" -name 'radeonsi_drv_video.so' -exec cp {} "$OUT_DIR/" \;
[ -f "$OUT_DIR/radeonsi_drv_video.so" ] || { echo "FAIL: radeonsi_drv_video.so not produced"; exit 1; }
echo "OK: Android VA libraries in $OUT_DIR:"
ls -l "$OUT_DIR"
for f in "$OUT_DIR"/*.so; do
    "$TOOLCHAIN/bin/llvm-readelf" -d "$f" 2>/dev/null | grep NEEDED || true
done
