# Hardware video decoding (Liverpool UVD)

Status: **implemented behind safety gates, not yet console-verified.**
Nothing in this feature is enabled by default. The stock boot path is
unchanged until Step 1 passes on real hardware (see below).

## Verdict in one paragraph

Liverpool (fat/Slim) has a UVD 4.2 decoder block. It can plausibly
hardware-decode **H.264** only — the silicon has no HEVC, VP9 or AV1
decoder, so 4K HEVC and most YouTube playback stay on the CPU on
fat/Slim consoles no matter what software does. Gladius (PS4 Pro) may
have a Polaris-derived HEVC decoder, but that is unverified in this
kernel tree and is **not** enabled here. The kernel in this project
never registers the UVD block today (the known-good boot log in
[reference-logs](reference-logs/fat-aeolia-gpu.txt) lists only
`cik_common, gmc_v7_0, cik_ih, dce_v8_0, gfx_v7_0, cik_sdma`), the
loader never extracts UVD firmware, and the shipped Android image's
VA-API libraries have not been inventoried on a console yet. Two
external data points matter and both are treated as hypotheses to
verify, not as proof for this tree:

- A community experiment (`meerzulee/linux-psx`,
  `experiments/ps4-uvd-driver`) reports frame-exact FFmpeg/VA-API H.264
  decode on Liverpool, but only with a custom experimental UVD runtime
  backend on a 7.2.11-psx kernel, an external `amdgpu/liverpool_uvd.bin`,
  and restrictions (no reset/suspend/unload after entry). That code is
  **not** ported here.
- The Strawberry kernel 7.3.x claims UVD/VCE hardware decode. This
  project pins its own 6.15.4 kernel; moving kernels is a separate
  decision, not part of this change.

## How the chain must work

```
Android app (MediaCodec / Codec2 c2.ffmpeg.*)
  -> Android-x86 FFmpeg Codec2 service (already in the image,
     copy-back mode: debug.ffmpeg-codec2.hwaccel.drm=0)
  -> libva + Mesa radeonsi VA driver (radeonsi_drv_video.so)
  -> /dev/dri/renderD128 (created in android-child.sh)
  -> amdgpu kernel UVD ring (uvd_v4_2_ip_block, gated probe patch)
  -> Liverpool UVD 4.2 hardware (H.264/MPEG-2/VC-1 class decode)
```

Mesa 24.0.8's `video-codecs` option only accepts `all, all_free, vc1dec,
h264dec, h264enc, h265dec, h265enc, av1dec, av1enc, vp9dec` — there is no
`mpeg2dec` choice, so CI builds the VA driver with
`-Dvideo-codecs=h264dec,vc1dec`. H.264 is the format this project needs;
MPEG-2 hardware decode would need a newer Mesa and is not claimed here.
Hardware HEVC/AV1/VP9 remain impossible on Liverpool (UVD 4.2).

Apps never call VA-API directly. Kodi/VLC/Jellyfin/Plex benefit only
through MediaCodec/Codec2. A direct VA-API path exists only outside
Android (plain PS4 Linux), which is what Step 1 tests.

## What this change does (all default-off)

| Piece | File | Behaviour |
| --- | --- | --- |
| Kernel probe | `patches/liverpool-uvd-probe.patch` (copy in `releases/release-1.0/kernel/`) | Registers `uvd_v4_2` for Liverpool **only** when `amdgpu.ps4_uvd=1` is on the kernel command line **and** public `amdgpu/bonaire_uvd.bin` is present in `/lib/firmware`. Firmware failure marks the instance harvested and boot continues (software decode). Gladius and VCE untouched. |
| Firmware | `tools/hwdecode/fetch-firmware.sh`, `runtime-additions.json` | Downloads AMD's public `bonaire_uvd.bin` from linux-firmware (kernel.org), verifies pinned SHA256 `30eed8d6…b96c9` (232752 bytes), redistributable under LICENCE.amdgpu. No Sony firmware, no keys, nothing extracted from a console. |
| Initramfs | `repack-runtime.py --additions` | Adds the verified firmware to `/lib/firmware/amdgpu/` in the initramfs (`tools/hwdecode/prepare-additions.py` assembles the additions dir in CI). Inert without the kernel parameter. |
| Android namespace | `runtime/opt/androidtv-ps4/android-child.sh` | Creates `/dev/dri/card0` + `renderD128` (666) when the host node exists, so the codec service can open VA-API even if ueventd ordering races. |
| Diagnostics | `runtime/usr/sbin/androidtv-ps4-start` (= `autoboot.sh`) | Logs UVD firmware presence, probe parameter state, kernel UVD log lines and VA-API vendor library inventory at every boot. Non-fatal. |
| Proof test | `tools/hwdecode/check-hwdecode.sh` | Plain-Linux Step 1 test: IP blocks, firmware, vainfo, generated 1080p H.264 clip, VA-API vs software frame-hash comparison, CPU wall-clock comparison. |
| Android check | `tools/hwdecode/check-android-vaapi.sh` | Read-only adb inventory: props, `/dev/dri`, VA libraries, registered `c2.ffmpeg.*` components. |
| CI | `.github/workflows/build.yml` | Checks, firmware fetch+verify, test-kernel build, host Mesa VA build, PKG build (fails if no `.pkg`), split-part GitHub Release on `main` (release job alone has `contents: write`). |

## Step 1 — prove the hardware outside Android (do this first)

You need: a PS4 running plain PS4 Linux (Strawberry USB boot or SSH),
the test kernel from CI (`kernel-test` artifact, `bzImage`), and the
public firmware. **Do not edit Android yet.**

1. Fetch firmware on any Linux machine and copy it to the console
   Linux filesystem at `/lib/firmware/amdgpu/bonaire_uvd.bin`:

   ```sh
   tools/hwdecode/fetch-firmware.sh ./additions
   # copy ./additions/lib/firmware/amdgpu/bonaire_uvd.bin to the console
   ```

2. Boot a kernel that has the probe, with `amdgpu.ps4_uvd=1` on its
   command line. Do this on a plain PS4 Linux install (Strawberry USB,
   SSH, or any distro you already boot): install the CI `bzImage` as
   that system's kernel, add the parameter to its bootloader entry, put
   the firmware under `/lib/firmware`, boot. **Rollback is nothing at
   all** — the Android install and its data are untouched, and the
   parameter disappears with the next boot of your normal kernel.

   **You cannot do this by FTP inside Android TV on a released 1.1
   package.** Three checks in the shipped loader make an in-place swap
   impossible, and a swap looks like a normal failed start rather than
   an error you can read:

   - `source/boot-payload.c` maps the kernel with an exact size
     (`image("/user/app/ps4-android/boot/bzImage", &kernel,
     ATV_KERNEL_BYTES)`); a different build fails with `rc=-2` before
     anything is loaded, and the post-load check requires
     `report.image_crc32 == ATV_KERNEL_CRC32` (`rc=-106`).
   - Both constants are baked into the payload when the package is
     built (`boot-inputs.h`, generated from the asset sizes by
     `build-release.py`), so they only match the kernel shipped in that
     package.
   - `source/install-prebuilt.c` (`install_boot()`) byte-compares every
     boot file — `bzImage`, `initramfs.cpio.xz`, `bootargs.txt`,
     `vram.txt`, `bzImage-baikal` — against the package copy at each
     launch and rewrites the ones that differ, so an FTP-edited
     `bootargs.txt` is reverted too.

   Testing inside Android therefore needs a package rebuilt with the
   test kernel and the parameter. CI can do that on request:
   **Actions → build → Run workflow → `uvd_test` = true** (with
   `PKG_URL` set, see the CI section below). That run builds
   `build/runtime/assets/bootargs.txt` with `amdgpu.ps4_uvd=1`
   appended, swaps in the CI kernel, marks the output
   `TEST-BUILD-uvd.txt`, and is barred from the release job by
   `inputs.uvd_test != true`. It is a test artifact: never distributed,
   never installed on a console that is not part of the test, and the
   probe is still fail-soft (no firmware or a rejected firmware only
   costs you software decode). Undo it by reinstalling the stock 1.1
   `.pkg`: delete the app from the PS4 home screen first (Android data
   lives in `/user/app/ps4-android` and is kept), then install 1.1
   again.

3. In the Linux shell, run the proof test (install `ffmpeg` and
   `vainfo`/`libva-mesa-driver` from your distro if missing):

   ```sh
   sh check-hwdecode.sh            # generates a 1080p H.264 clip
   sh check-hwdecode.sh file.mkv   # or test your own H.264 file
   ```

4. Read the verdict by exit code:

   | Code | Meaning | Next step |
   | --- | --- | --- |
   | `0` PASS | UVD block up, firmware accepted, VA-API decode frame-exact vs software | Go to Step 2 below. |
   | `2` | No UVD IP block in dmesg | Test kernel/parameter not active. Check `grep ps4_uvd /proc/cmdline` and the `detected ip block` lines. |
   | `3` | Firmware missing or rejected | If *missing*: fetch step wrong. If *rejected* (Bonaire firmware not accepted by Liverpool): **stop here** — see decision tree. |
   | `4` | No VA driver/render node | Install distro `libva-mesa-driver` + `vainfo`, or use the CI `mesa-vaapi` artifact. Not a kernel problem. |
   | `5` | Decode error or frame mismatch | Attach `hwdecode-report.txt` + dmesg to an issue. Do not enable in Android. |

### Decision tree if the public firmware is rejected

The linux-psx experiment needed a custom backend plus
`amdgpu/liverpool_uvd.bin`. Obtaining that file means extracting it
from your own console's system software. That conflicts with the
"publicly distributed firmware only" rule for this project, so it is
**not** done here and no such file is redistributed. Options if Step 1
fails at code 3, in order:

1. Evaluate the Strawberry 7.3.x kernel as a separate, larger project
   (it claims working UVD; its boot/runtime integration differs).
2. Port the linux-psx experimental runtime as its own gated experiment
   (large; GPL; needs its maintainer's restrictions accepted).
3. Accept software H.264 decoding on fat/Slim and rely on server-side
   H.264 transcodes for Jellyfin/Plex.

## Step 2 — Android integration (only after Step 1 PASS)

1. Add `amdgpu.ps4_uvd=1` to the production `bootargs.txt` asset (one
   line, in the same change that ships the test kernel as `bzImage`).
   Without Step 1 PASS this must not ship.
2. Boot Android and run `tools/hwdecode/check-android-vaapi.sh`.
   Confirm `/dev/dri/renderD128`, props (`media.sf.hwaccel=1`,
   `debug.ffmpeg-codec2.hwaccel.drm=0` copy-back), and the
   `hardware.txt`/progress log UVD lines from the boot script.
3. **Android VA libraries (VERIFY on first boot):** if the boot log
   says `VA-API vendor libraries: none found`, the BRTDTV base image
   has no `radeonsi_drv_video.so`/`libva.so`. c2.ffmpeg then falls back
   to software (safe, no gain). Building Bionic VA libraries is the
   remaining piece; the CI `mesa-vaapi-android` job attempts it and is
   non-gating until proven. Do not copy glibc-built `.so` files into
   Android — they will not load.
4. Per-app checklist (record CPU before/after with
   `adb shell dumpsys cpuinfo` while the same clip plays):

   | App | Path | Expected on Liverpool | CPU before | CPU after |
   | --- | --- | --- | --- | --- |
   | Kodi 21.3 | MediaCodec (c2.ffmpeg) | H.264 hardware if VA libs present | software | pending on-console |
   | VLC 3.7.1 | MediaCodec | H.264 hardware if VA libs present | software | pending on-console |
   | Jellyfin Android TV | ExoPlayer → MediaCodec | H.264 direct-play hardware; HEVC transcode to H.264 on server for hardware path | software | pending on-console |
   | Plex | MediaCodec | H.264 direct-play hardware; HEVC needs server transcode | software | pending on-console |
   | YouTube (SmartTube/YouTube TV) | MediaCodec, mostly VP9/AV1 | **No gain expected** — Liverpool has no VP9/AV1 decoder; sign-in required as today | software | pending (expect ~unchanged) |

5. Rollback at any point: remove `amdgpu.ps4_uvd=1` from bootargs.
   The firmware file and libraries become inert; decoding returns to
   software with no other change.

## Codec expectations by console

| Codec | Liverpool (fat/Slim) | Gladius (Pro) |
| --- | --- | --- |
| H.264 1080p high-bitrate | UVD 4.2 — target of this probe | likely, unverified here |
| H.264 4K | above UVD 4.2 design envelope — do not promise | unverified |
| HEVC/H.265 | **no hardware decoder in silicon** | possibly (Polaris-derived) — unverified, not enabled |
| VP9 / AV1 | no hardware decoder | no (VP9 not in Gladius UVD claims) |

## CI (Step 3)

`.github/workflows/build.yml` runs on push/PR:

- `checks` — offline tests (`test_hwdecode.py`, shell syntax, manifest
  hashes, patch sanity).
- `firmware` — fetches and hash-verifies the public firmware.
- `kernel` — **fetch by SHA, not clone**: the pinned commit
  `be8199c3c1617239c2b798663e86bc0dd22d2bdb` in
  `https://github.com/crashniels/linux.git` (default; override with repo
  variable `KERNEL_REPO_URL`) is not reachable from any branch tip, so a
  clone plus checkout fails. The job runs `git init`, `git remote add`,
  `git fetch --depth 1 origin <sha>` (~90 s) and checks out `FETCH_HEAD`,
  applies the primary-formats and UVD probe patches with plain
  `git apply` (both were regenerated with exact context for this tree;
  `git apply` has no fuzz tolerance), builds `bzImage`, and uploads it as
  the `kernel-test` artifact. Verified green in CI.
- `mesa-vaapi` — builds the host Mesa 24.0.8 radeonsi VA driver for the
  Step 1 Linux test and uploads `build/vaapi-host/` (contains
  `radeonsi_drv_video.so`). Verified green in CI with this exact recipe:
  `-Dgallium-drivers=radeonsi -Dvulkan-drivers= -Dplatforms=x11
  -Dglx=disabled -Dvideo-codecs=h264dec,vc1dec`. Ubuntu 24.04 needs the
  full X11/XCB development set (`libxcb-dri2-0-dev`, `libxcb-glx0-dev`,
  `libx11-xcb-dev`, `libxext-dev`, …) and offers no
  `wayland-egl-backend.pc`, hence the X11-only, GLX-off configuration.
  Mesa 24.0 still refuses to build DRI drivers with no windowing system,
  and an empty `-Dplatforms=` therefore fails.
- `mesa-vaapi-android` — best-effort, non-gating attempt at Bionic VA
  libraries (see Step 2.3).
- `package` — follows `docs/BUILD.md`: pinned deps, base PKG download
  (`PKG_URL` repo variable; default is the MediaFire link in
  `docs/DOWNLOAD.md`, SHA256-verified), asset extraction, runtime
  repack with additions, `build-release.py`. **Fails if no `.pkg` is
  produced.** Uploads the `.pkg`, checksums and logs as artifacts.

  MediaFire answers **HTTP 403 to GitHub-hosted runners**, and the 3.12 GiB
  base image has no other public host (GitHub caps release assets at 2 GiB),
  so a hosted run cannot fetch it. The job no longer substitutes the
  upstream 1.0 package: that base ships no `mt7668-wifi.tar.gz` or
  `bzImage-baikal`, and none of its asset hashes match the pinned 1.1
  values in `runtime-inputs.json`. When the default MediaFire URL is
  unreachable the job records `BASE_UNAVAILABLE`, skips the packaging
  steps, and finishes with a warning plus a step summary. Set the
  repository variable `PKG_URL` to a direct mirror of
  `Android-TV-for-PS4-1.1-b132.pkg` (3,123,380,224 bytes, SHA256
  `092b97255e12e6a6fbe4049b170c3a32acf0c9ecf2b6574c46deb48d8ae67286`) to
  build the `.pkg` in CI, or build locally per `docs/BUILD.md`. Kernel,
  UVD firmware and host Mesa VA artifacts are unaffected either way.
- `release` — **only on push to `main`**, and the only job with
  `permissions: contents: write`. Publishes a GitHub Release with the
  `.pkg` split into <2 GiB parts (the 3.1 GB package exceeds GitHub's
  per-file limit, same approach as the 1.0 release), `SHA256SUMS.txt`,
  the test kernel and build notes.

## Open VERIFY list (needs a console)

- Does Liverpool accept public `bonaire_uvd.bin` (Step 1, code 3)?
- Does `uvd_v4_2_hw_init` ring test pass, or hang/timeout?
- Does the pinned 6.15.4 fork `cik.c` still carry the commented UVD
  line this patch targets? (CI kernel job fails loudly if not.)
- Does the BRTDTV image ship `libva.so` + `radeonsi_drv_video.so`?
- Exact `bootargs.txt` path/format on an installed system.
- Frame-exactness and CPU numbers per app (Step 2 table).
