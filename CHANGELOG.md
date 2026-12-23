# Changelog

All notable changes to `mruby-gpu-camera` are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-24

Release adding GPU-accelerated YUYV-to-RGB color output (`cam.read_rgb` with `range: :full` and `range: :limited`, Core API 0.3, embedded SPIR-V checked in CI, mruby + Spinel).

### Added

- **Color in limited range** ([#15](https://github.com/yujiteshima/mruby-gpu-camera/pull/15)):
  - `cam.read_rgb(range: :limited)`, for mruby and for Spinel: BT.601 for frames in which Y is 16 for black and 235 for white, as most cameras give them. `range: :full` is the default, and gives the same bytes as `read_rgb` did before. Any other `range:` raises `ArgumentError`, or `TypeError` when it is not a Symbol, and uses no frame up.
  - The same shader and the same single dispatch convert both ranges, in integers. The bytes are those of the exact formula, rounded to the nearest, for every Y, U and V.
  - Core API 0.3: `gpu_cam_read_rgb_range` and `enum gpu_cam_color_range`.
- **Color frames** ([#14](https://github.com/yujiteshima/mruby-gpu-camera/pull/14)):
  - `cam.read_rgb`, for mruby and for Spinel: the next frame as a `GPU::UInt8` of shape `[height, width, 3]` (red, green, blue), from devices and from files, with the timestamps, the errors and the end of file of `read_gray`.
  - The GPU converts the YUYV by BT.601 in full range (`shader/yuyv_to_rgb.comp`), in integers, without 8-bit storage. The dispatch waits in the deferred batch, labelled `yuyv_to_rgb`.
  - Core API 0.2: `gpu_cam_read_rgb` and `gpu_cam_shutdown`.
  - CI makes the SPIR-V again from its source, compares it with the commit and runs `spirv-val` on it.

## [0.1.0] - 2026-12-20

First release of `mruby-gpu-camera` (tagged `v0.1.0`).

### Added

- **V4L2 capture and recorded YUYV replay** ([#4](https://github.com/yujiteshima/mruby-gpu-camera/pull/4)):
  - `GPU::Camera.open(device, width, height)` for Linux V4L2 devices delivering uncompressed YUYV (YUY2) over mmap buffers.
  - `GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: nil)` for headerless raw YUYV files (with optional row stride) on every platform.
  - `GPU::Camera.v4l2?`, `read_gray` (extracting luma into a `GPU::UInt8` of shape `[height, width]` directly in a mapped GPU buffer, NEON on arm64), `width`, `height`, `rewind`, `close`, `closed?`, and `GPU::Camera::Error`.
  - Newest-frame queue draining with a three-frame-period staleness check, skipping damaged buffers, and a 5-second timeout.
  - Simulated V4L2 driver and runtime C API tests in `test/capi/` (`GPUCameraTest::SimCamera`), plus `examples/capture.rb`, `examples/latency.rb`, and `examples/bench_luma.rb`.
- **Monotonic timestamps** ([#6](https://github.com/yujiteshima/mruby-gpu-camera/pull/6)):
  - `GPU::Camera.now` (`CLOCK_MONOTONIC` seconds as a `Float`), `cam.timestamp`, and `cam.timestamp_source` (`:driver`, `:host`, or `:fps`).
  - `fps:` and `start:` options on `open_file` (with validation against range limits; `start:` without `fps:` raises `ArgumentError`).
  - Fallback to `:host` timestamps when a driver buffer is not flagged monotonic, is zero, is ahead of the clock, or lags behind on a freshly waited frame.
  - `examples/timestamps.rb` and live-device verification steps in `docs/raspberry-pi-check.md`.
- **Plain-C core and Spinel package** ([#8](https://github.com/yujiteshima/mruby-gpu-camera/pull/8), [#10](https://github.com/yujiteshima/mruby-gpu-camera/pull/10), [#11](https://github.com/yujiteshima/mruby-gpu-camera/pull/11), [#12](https://github.com/yujiteshima/mruby-gpu-camera/pull/12)):
  - Split camera capture, timestamps, and luma copying into plain C in `src/core/` (`gpu_camera_core.h`) with no mruby headers; kept the mruby binding in `src/camera.c`.
  - Refreshed `src/core/gpu_core.h` from `mruby-gpu-runtime` `c62e7b5` (`#10`).
  - Added `spin.toml`, `gpu_camera.rb` (`GPU::CamNative` FFI binding), and `test/spinel/` (5 programs, 3 also run under mruby and compared byte-for-byte).
  - Pointed `gpu_narray` dependency in `spin.toml` at `main` (`#12`).
- **Release documentation**:
  - Added `CHANGELOG.md` and `docs/mgem-list.md` (draft `mruby/mgem-list` entry and submission checklist).

### Fixed

- Compared simulated `VIDIOC_QBUF` failures against the platform's own `strerror(errno)` text instead of hardcoded glibc wording (`"Input/output error"`), fixing Android bionic (`"I/O error"`) ([#9](https://github.com/yujiteshima/mruby-gpu-camera/pull/9)).

### Known limitations in 0.1.0

- Live capture supports Linux V4L2 devices only; other platforms build without V4L2 and support `open_file` only.
- Uncompressed YUYV (YUY2) luma (`GPU::UInt8`) only: no color output, no MJPEG/NV12/H.264 decoding, and no Raspberry Pi CSI camera modules (`libcamera`).
- Single-threaded process-wide core state (not safe for concurrent use from multiple threads).
- Real USB camera testing (steps 4–6 and 9 of `docs/raspberry-pi-check.md`, including Example 1 with a live camera) has not yet been performed; live-capture logic is tested against the simulated driver in `test/capi/`.
- No sidecar timestamp file format for recorded raw YUYV yet.
