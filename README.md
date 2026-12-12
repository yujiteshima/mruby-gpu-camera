# mruby-gpu-camera

[![CI](https://github.com/yujiteshima/mruby-gpu-camera/actions/workflows/ci.yml/badge.svg)](https://github.com/yujiteshima/mruby-gpu-camera/actions/workflows/ci.yml)

> **Camera input for mruby's GPU gems: V4L2 frames straight into GPU arrays.**

🚧 **Work in progress**, as part of the Ruby Association Grant 2026 project "Expanding GPU computing libraries for mruby" ([selection result](https://www.ruby.or.jp/en/news/20261102)).

```ruby
cam = GPU::Camera.open("/dev/video0", 640, 480)   # a V4L2 camera that gives YUYV
frame = cam.read_gray                             # GPU::UInt8, shape [480, 640]: the luma
# ... crop, filter and transform it with mruby-gpu-narray, on the GPU ...
cam.close
```

A frame is a `GPU::UInt8` array of [mruby-gpu-narray](https://github.com/yujiteshima/mruby-gpu-narray): a buffer of [mruby-gpu-runtime](https://github.com/yujiteshima/mruby-gpu-runtime) of shape `[height, width]`, already in GPU memory when `read_gray` returns.

It moves the V4L2 capture of [mruby-gpu](https://github.com/yujiteshima/mruby-gpu) onto mruby-gpu-runtime. Progress is tracked in the [GitHub Project](https://github.com/users/yujiteshima/projects/3).

## API

| | |
|---|---|
| `GPU::Camera.open(device, width, height)` | Open a V4L2 device, such as `"/dev/video0"`, and start streaming YUYV. Linux only. |
| `GPU::Camera.open_file(path, width, height, stride = 2 * width)` | Open a file of recorded YUYV frames. Works on every system. |
| `GPU::Camera.v4l2?` | Whether this build can open devices. |
| `cam.read_gray` | The luma of the next frame, as a `GPU::UInt8` of shape `[height, width]`. `nil` after the last frame of a file. |
| `cam.width`, `cam.height` | The size of the frames. |
| `cam.rewind` | Start a file from its first frame again. |
| `cam.close`, `cam.closed?` | Stop streaming and close the device or the file. A camera that is no longer referenced is closed by the GC. |

Things to know:

- **The driver chooses the size.** `open` asks for `width` × `height`, and a camera that cannot give it chooses the nearest size it can. `cam.width` and `cam.height` say what the frames really are.
- **`read_gray` returns the newest frame, if it is fresh.** A camera keeps delivering while the program works on the last frame. `read_gray` takes the frames that queued up meanwhile, gives all but the newest back to the driver, and returns that one if it is at most three frame periods old by the driver's timestamp. If it is older, the program was away for longer than the driver's buffers (four, as a rule) last and newer frames were lost, so `read_gray` waits for the next frame instead: at 30 frames/s that takes 25 to 60 ms, because a camera starts filling a buffer only at the start of a frame. A frame that the driver marks as damaged is skipped. `read_gray` raises `GPU::Camera::Error` when no good frame arrives within 5 seconds. The frame period comes from the frames' timestamps; with a driver whose timestamps are not on the monotonic clock, a frame counts as old when all buffers were full.
- **The device must give YUYV** (also called YUY2), uncompressed. USB (UVC) cameras do. `open` raises when the driver chooses another format. Raspberry Pi camera modules on the CSI connector go through libcamera and are not opened by this gem.
- **Errors.** A device or a file that cannot be opened or read raises `GPU::Camera::Error` (a `StandardError`), with the path and the reason. A size that cannot be YUYV, such as an odd width, raises `ArgumentError`.

[docs/numpy-mapping.md](docs/numpy-mapping.md) lists the OpenCV calls these correspond to.

## Recorded frames

`GPU::Camera.open_file` reads frames from a file, so that a program can be developed and tested without a camera, and on systems without V4L2 (macOS, for example).

```ruby
cam = GPU::Camera.open_file("frames_640x480.yuyv", 640, 480)
while (frame = cam.read_gray)
  # ...
end
```

The file is raw YUYV: frame after frame, each `width * height * 2` bytes, with no header. The caller gives the size. This is what the usual tools write, so a recording needs no conversion:

```sh
# three frames from a camera
v4l2-ctl -d /dev/video0 --set-fmt-video=width=640,height=480,pixelformat=YUYV \
         --stream-mmap --stream-count=3 --stream-to=frames_640x480.yuyv

# or from any video or image
ffmpeg -i input.mp4 -frames:v 3 -s 640x480 -f rawvideo -pix_fmt yuyv422 frames_640x480.yuyv
```

`open_file` raises `GPU::Camera::Error` when the file's size is not a whole number of frames of the given size. That catches many mistakes, but not every wrong size: a file of 640×480 frames opened as 320×960 has the same number of bytes a frame, is accepted, and gives wrong pictures. The file carries no size, so check the first frame by eye (`examples/capture.rb` saves it as an image).

Some devices pad their rows: a row takes more than `width * 2` bytes (`v4l2-ctl --get-fmt-video` shows it as `Bytes per Line`). A recording from such a device keeps the padding. Give the row's length in bytes as the fourth argument, and `read_gray` leaves the padding out:

```ruby
cam = GPU::Camera.open_file("frames_1278x720.yuyv", 1278, 720, 2560)
```

## How the luma reaches the GPU

YUYV packs two pixels into four bytes, `Y0 U Y1 V`, so the luma is every second byte. `read_gray` takes those bytes on the CPU, from the driver's mmap buffer straight into the mapped memory of a new GPU buffer (NEON on arm64). The frame never passes through a Ruby String, and the driver's buffer goes back to the driver as soon as the bytes are copied.

The other way would be to upload the whole YUYV frame and take Y out in a compute shader. It was not chosen, because its first half already costs as much as the whole of this one:

- Uploading YUYV writes `2 * width * height` bytes into GPU memory. Taking Y on the way writes half of that, and reads the same source bytes.
- The shader would then be one more dispatch for the device to run and for the program to wait for, and the frame would need a second buffer twice the size of the result.
- Vulkan cannot use the driver's buffer in place through mruby-gpu-runtime, so the upload cannot be avoided.

`examples/bench_luma.rb` times both copies into mapped GPU buffers. For 640×480 on an Apple M6 (MoltenVK), the luma copy and the YUYV upload each take about 0.03 ms a frame; in a Linux virtual machine on the same Mac, on lavapipe, 0.023 ms and 0.041 ms. The Raspberry Pi 5 has not been measured yet.

## Build

Add the gem to your mruby build configuration. mruby fetches mruby-gpu-runtime and mruby-gpu-narray with it.

```ruby
MRuby::Build.new do |conf|
  conf.toolchain :gcc
  conf.gembox 'default'
  conf.gem github: 'yujiteshima/mruby-gpu-camera', branch: 'main'
end
```

It needs the Vulkan loader and a Vulkan driver, as mruby-gpu-runtime does (`libvulkan-dev` on Debian and Raspberry Pi OS). V4L2 needs only the Linux headers that come with the C library. On another system the gem builds without the V4L2 code: `GPU::Camera.open` raises `GPU::Camera::Error`, and `GPU::Camera.open_file` works.

## Tests

The tests need no camera. They read `test/fixtures/frames_64x48.yuyv`, and write the larger files they need, such as two frames of 640×480, when they run.

```sh
mruby test/camera_test.rb     # the last line is ALL TESTS PASSED
```

Most tests read a frame as a program does, through mruby-gpu-narray: its shape, its values, a crop, a cast to `GPU::SFloat`. The test-only gem in `test/capi` adds what Ruby cannot reach:

- tests that read the buffer's bytes, dtype and shape below mruby-gpu-narray, through the C API of mruby-gpu-runtime
- tests of reading from a device. `GPUCameraTest::SimCamera` is the code of `GPU::Camera`, built a second time over a simulated V4L2 driver with a simulated clock. The tests pause the program for a chosen time and check which frame each `read_gray` returns and how long it waited, and what happens when the driver marks frames as damaged, refuses a buffer, or the camera is unplugged.
- the benchmark of `examples/bench_luma.rb`

List it in the build configuration, after this gem, to run every test:

```ruby
conf.gem '/path/to/mruby-gpu-camera'
conf.gem '/path/to/mruby-gpu-camera/test/capi'
```

CI runs them on mruby 3.4.0 and 4.0.0, on x64 and arm64, with Mesa lavapipe. [docs/raspberry-pi-check.md](docs/raspberry-pi-check.md) is the check with a real camera.

## Not yet

- Monotonic timestamps on frames, for lining them up with other sensors
- Colour: `read_gray` returns luma only
- Formats other than YUYV (MJPEG, NV12), and Raspberry Pi camera modules

## License

MIT
