# mruby-gpu-camera

[![CI](https://github.com/yujiteshima/mruby-gpu-camera/actions/workflows/ci.yml/badge.svg)](https://github.com/yujiteshima/mruby-gpu-camera/actions/workflows/ci.yml)

> **Camera input for mruby's GPU gems: V4L2 frames straight into GPU arrays.**

🚧 **Work in progress**, as part of the Ruby Association Grant 2026 project "Expanding GPU computing libraries for mruby" ([selection result](https://www.ruby.or.jp/en/news/20261102)).

```ruby
cam = GPU::Camera.open("/dev/video0", 640, 480)   # a V4L2 camera that gives YUYV
frame = cam.read_gray                             # GPU::UInt8, shape [480, 640]: the luma
t = cam.timestamp                                 # when it was captured: seconds on CLOCK_MONOTONIC
color = cam.read_rgb(range: :limited)             # GPU::UInt8, shape [480, 640, 3]: the next frame, in color
# ... crop, filter and transform them with mruby-gpu-narray, on the GPU ...
cam.close
```

A frame is a `GPU::UInt8` array of [mruby-gpu-narray](https://github.com/yujiteshima/mruby-gpu-narray): a buffer of [mruby-gpu-runtime](https://github.com/yujiteshima/mruby-gpu-runtime) of shape `[height, width]`, already in GPU memory when `read_gray` returns. `read_rgb` returns one of shape `[height, width, 3]`, which the GPU computes from the camera's YUYV ([Color](#color)).

It moves the V4L2 capture of [mruby-gpu](https://github.com/yujiteshima/mruby-gpu) onto mruby-gpu-runtime. Progress is tracked in the [GitHub Project](https://github.com/users/yujiteshima/projects/3).

## API

| | |
|---|---|
| `GPU::Camera.open(device, width, height)` | Open a V4L2 device, such as `"/dev/video0"`, and start streaming YUYV. Linux only. |
| `GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: nil)` | Open a file of recorded YUYV frames. Works on every system. With `fps:`, the frames have timestamps, from `start:` on (0.0 unless given). `start:` without `fps:` raises `ArgumentError`. |
| `GPU::Camera.v4l2?` | Whether this build can open devices. |
| `GPU::Camera.now` | The clock of the timestamps, read now: `CLOCK_MONOTONIC`, in seconds, as a Float. |
| `cam.read_gray` | The luma of the next frame, as a `GPU::UInt8` of shape `[height, width]`. `nil` after the last frame of a file. |
| `cam.read_rgb(range: :full)` | The next frame in color, as a `GPU::UInt8` of shape `[height, width, 3]`: the red, green and blue of each pixel. `range:` is that of the frame's Y, U and V: `:full`, or `:limited`, which most cameras give (see [Color](#color)). `nil` after the last frame of a file. |
| `cam.timestamp` | When the last frame that `read_gray` or `read_rgb` returned was captured: seconds on `CLOCK_MONOTONIC`, as a Float. `nil` before the first frame, and for a file opened without `fps:`. |
| `cam.timestamp_source` | Where that time comes from: `:driver`, `:host` or `:fps` (see [Timestamps](#timestamps)). `nil` when there is no timestamp. |
| `cam.width`, `cam.height` | The size of the frames. |
| `cam.rewind` | Start a file from its first frame again. |
| `cam.close`, `cam.closed?` | Stop streaming and close the device or the file. A camera that is no longer referenced is closed by the GC. |

Things to know:

- **The driver chooses the size.** `open` asks for `width` × `height`, and a camera that cannot give it chooses the nearest size it can. `cam.width` and `cam.height` say what the frames really are.
- **A read returns the newest frame, if it is fresh.** A camera keeps delivering while the program works on the last frame. `read_gray` and `read_rgb` take the frames that queued up meanwhile, give all but the newest back to the driver, and return that one if it is at most three frame periods old by the driver's timestamp. If it is older, the program was away for longer than the driver's buffers (four, as a rule) last and newer frames were lost, so the read waits for the next frame instead: at 30 frames/s that takes 25 to 60 ms, because a camera starts filling a buffer only at the start of a frame. A frame that the driver marks as damaged is skipped. The read raises `GPU::Camera::Error` when no good frame arrives within 5 seconds. The frame period comes from the frames' timestamps; with a driver whose timestamps are not on the monotonic clock, a frame counts as old when all buffers were full.
- **Each read takes a frame of its own.** `read_gray` and then `read_rgb` return the luma of one frame and the colors of the next, not two forms of one frame.
- **The device must give YUYV** (also called YUY2), uncompressed. USB (UVC) cameras do. `open` raises when the driver chooses another format. Raspberry Pi camera modules on the CSI connector go through libcamera and are not opened by this gem.
- **Errors.** A device or a file that cannot be opened or read raises `GPU::Camera::Error` (a `StandardError`), with the path and the reason. A size that cannot be YUYV, such as an odd width, raises `ArgumentError`. So does a `range:` that is neither `:full` nor `:limited`, and one that is not a Symbol raises `TypeError`; neither uses a frame up.

[docs/numpy-mapping.md](docs/numpy-mapping.md) lists the OpenCV calls these correspond to.

## Color

`read_rgb` returns the next frame as a `GPU::UInt8` of shape `[height, width, 3]`: the red, green and blue of each pixel, in that order. [mruby-gpu-image](https://github.com/yujiteshima/mruby-gpu-image) writes such an array to a PNG file:

```ruby
GPU::Image.write_png("frame.png", cam.read_rgb(range: :limited))
```

The conversion is BT.601, and `range:` says which bytes the frame uses for black, for white and for the strongest colors. With Y, U and V as the bytes of the frame, `range: :full`, which is what `read_rgb` takes when none is given, is

```
R = Y + 1.402 (V - 128)
G = Y - (0.114 * 1.772 (U - 128) + 0.299 * 1.402 (V - 128)) / 0.587
B = Y + 1.772 (U - 128)
```

and `range: :limited` is

```
R = 255/219 (Y - 16) + 255/224 * 1.402 (V - 128)
G = 255/219 (Y - 16) - 255/224 * (0.114 * 1.772 (U - 128) + 0.299 * 1.402 (V - 128)) / 0.587
B = 255/219 (Y - 16) + 255/224 * 1.772 (U - 128)
```

Each is rounded to the nearest integer, a half up, and clamped to 0..255. The two factors of G come to about 0.344136 and 0.714136 in full range, and to 0.391762 and 0.812968 in limited range.

- **Give `range: :limited` for a camera**, unless you know that it gives full range. In limited range Y is 16 for black and 235 for white, and U and V are 16 to 240. The Linux kernel's documentation says that all the capture hardware it supports gives it, webcams included ([Colorspace sRGB](https://docs.kernel.org/userspace-api/media/v4l/colorspaces-details.html)), and OpenCV's `cap.read()` takes a camera's YUYV as limited range too. In full range Y is 0 for black and 255 for white.
- **The program says the range, and `read_rgb` does not check it.** A recording does not carry it, and `read_rgb` does not look at what the driver says. The wrong one gives a wrong picture and no error. Limited range taken as full is flat: its black is 16 and its white 235. Full range taken as limited loses what is darker than 16 or brighter than 235. Step 10 of [docs/raspberry-pi-check.md](docs/raspberry-pi-check.md#10-color) shows which one a camera gives.
- **The bytes are exactly the formula's.** The shader, [`shader/yuyv_to_rgb.comp`](shader/yuyv_to_rgb.comp), computes in integers, so every device gives the same bytes, and one dispatch does it in either range. They were compared with the formulas for all 2^24 values of Y, U and V, in both ranges, on an Apple M6.
- **In limited range a Y below 16 or above 235 is used as it is**, blacker than black or whiter than white, and not taken as 16 or 235 first. It shows only where U and V bring the color back into 0..255: a gray comes out as 0 or 255 either way.
- **Two pixels share U and V.** YUYV has one U and one V for every two pixels, `Y0 U Y1 V`, and both pixels get them as they are. Nothing is interpolated.
- **`read_gray` has no range.** It returns the Y bytes as they are. Where U and V are 128, R, G and B are all that Y in full range, and 255/219 (Y - 16) in limited range.
- **`read_rgb` does not wait for the GPU.** When it returns, the frame's bytes are in GPU memory, and a device has its buffer back. The conversion waits in the deferred batch of mruby-gpu-runtime, as the operations of mruby-gpu-narray do, and runs with what the program does with the frame, when a value is asked for. `GPU.profile` lists it as `yuyv_to_rgb`.

[docs/numpy-mapping.md](docs/numpy-mapping.md#color) has the same conversions in NumPy, and how far OpenCV's are from them.

## Timestamps

A program that lines up frames with another sensor's samples needs to know when each frame was captured. After `read_gray` or `read_rgb` returns a frame, `cam.timestamp` is that time. This section says `read_gray` for both:

```ruby
frame = cam.read_gray
t = cam.timestamp   # for example 5231.482913
```

- **The clock is `CLOCK_MONOTONIC`, and the unit is seconds, as a Float.** It counts from when the machine started, never goes back, and is not moved when the date is set. It is the clock the Linux kernel stamps V4L2 buffers with.
- **The time is the driver's.** `read_gray` takes it from the V4L2 buffer of the frame it returns (`V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC`). `cam.timestamp_source` is then `:driver`.
- **Which moment of the frame it is depends on the driver and its settings.** uvcvideo, Linux's driver for USB (UVC) cameras, as it is set up by default (`hwtimestamps=0`), stamps a frame when its first data arrives at the host. `read_gray` returns the frame after all of it has arrived, tens of milliseconds later at 30 frames/s, and the timestamp is the earlier time. With `hwtimestamps=1` uvcvideo replaces that time with one worked out from the camera's own clock. Other drivers stamp the end of a frame, a frame period later. A driver says which in the buffer's flags (`V4L2_BUF_FLAG_TSTAMP_SRC_SOE` or `_EOF`); this gem does not read them, and returns the driver's time as it is. The exposure itself is earlier than any of these, by an amount that depends on the camera.
- **A driver whose timestamp is not a time on that clock** gives nothing to compare. `read_gray` then reads the clock itself when it takes the frame from the driver, and `cam.timestamp_source` is `:host`. That time is later than the capture, by the time the frame took to arrive and the time it waited for the program. This happens when the buffer is not flagged as monotonic, and when it is flagged but its timestamp cannot be a time on the clock:
  - it is zero, or more than a second ahead of the clock. uvcvideo with `clock=realtime` stamps its buffers with the date and still flags them as monotonic.
  - it is behind the clock by more than 2 seconds and 10 frame periods, on a frame that arrived while `read_gray` was waiting for it. Such a frame has not waited anywhere, so the driver's clock is behind; the frames after it are treated the same until one arrives with a timestamp that is not. A frame that did wait for the program keeps its old timestamp, and is given back for its age.

  A driver whose timestamps are behind by less than that, but by more than three frame periods, is not caught: its frames all count as old, and `read_gray` raises after 5 seconds without returning one. No driver is known to do that.
- **The timestamp belongs to the last frame that was returned.** A `read_gray` that raises, or that returns `nil` at the end of a file, leaves it as it was.
- **It is exact to a microsecond**, which is what V4L2 gives. A Float holds that for longer than any machine stays up, in a build where a Float is a double (the default). In a build with `MRB_USE_FLOAT32` it is too coarse: a tenth of a millisecond after half an hour of uptime, and worse later.

### Reading the same clock elsewhere

The samples of another sensor must be stamped on the same clock, on the same machine: the clock starts at zero each time the machine starts, so a time means nothing on another machine or after a restart.

| Where | How |
|---|---|
| mruby, with this gem | `GPU::Camera.now` |
| C | `struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);` then `ts.tv_sec + ts.tv_nsec * 1e-9` |
| CRuby | `Process.clock_gettime(Process::CLOCK_MONOTONIC)` |
| Python | `time.clock_gettime(time.CLOCK_MONOTONIC)` |

All four return seconds as a float. Do not use `Time.now`: it is the date, which is another clock, and it jumps when the date is corrected. `CLOCK_MONOTONIC_RAW` and `CLOCK_BOOTTIME` are other clocks too.

```ruby
samples = []                                             # [time, distance]
samples << [GPU::Camera.now, lidar.read_distance]        # stamp each sample when it is read (lidar is your own object)
# ...
frame = cam.read_gray
nearest = samples.min_by { |time, _| (time - cam.timestamp).abs }
```

A sample stamped like this carries the time it reached the program, which is later than its measurement by the time it spent on the wire and in the serial driver.

### Recorded frames

A file of raw YUYV carries no times. Say what its frame rate was, and frame n gets the timestamp `start + n / fps`, with `cam.timestamp_source` `:fps`:

```ruby
cam = GPU::Camera.open_file("frames_640x480.yuyv", 640, 480, fps: 30)                  # 0.0, 0.0333, 0.0667, ...
cam = GPU::Camera.open_file("frames_640x480.yuyv", 640, 480, fps: 30, start: 5231.48)  # 5231.48, 5231.5133, ...
```

`fps:` must be 0.001 to 1000000, and `start:` within 1e9 seconds of zero (31 years); the last frame of the file may be at most 2**32 seconds from zero. Inside these limits each frame is at a time of its own, exact to a microsecond; outside them `open_file` raises `ArgumentError`. `start:` without `fps:` raises `ArgumentError` too.

`start:` is the time of the first frame, for a recording that was made together with another sensor's samples: give the time of the first frame on the clock of those samples. Without `fps:` the frames have no timestamp, and `cam.timestamp` is `nil`: a frame rate that was only assumed would line frames up with the wrong samples without a sign of it. `cam.rewind` starts the times again with the frames. The times are those of a camera that never drops a frame; `examples/timestamps.rb` prints the real ones of a camera.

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

For most videos and images this ffmpeg command writes limited range, but for a JPEG or an MJPEG video it writes full range, and it leaves HD video in BT.709, where `read_rgb` takes every frame as BT.601 ([Color](#color)). To make a recording for `read_rgb(range: :limited)` from any of them, give `-vf scale=640:480:out_range=limited:out_color_matrix=bt601` in place of `-s 640x480`.

`open_file` raises `GPU::Camera::Error` when the file's size is not a whole number of frames of the given size. That catches many mistakes, but not every wrong size: a file of 640×480 frames opened as 320×960 has the same number of bytes a frame, is accepted, and gives wrong pictures. The file carries no size, so check the first frame by eye (`examples/capture.rb` saves it as an image).

Some devices pad their rows: a row takes more than `width * 2` bytes (`v4l2-ctl --get-fmt-video` shows it as `Bytes per Line`). A recording from such a device keeps the padding. Give the row's length in bytes as the fourth argument, and both reads leave the padding out:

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

`read_rgb` does it the other way, because color takes arithmetic for every byte of the result, and that is the GPU's work. The CPU copies the rows as they are, without their padding, into a mapped buffer, and one dispatch writes the RGB into another. One invocation of the shader turns four pixels, which are two 32-bit words of YUYV, into exactly three 32-bit words of RGB. So no two invocations write the same word, whatever the width is, and the device needs no 8-bit storage access. The buffer with the YUYV goes back to the runtime's pool when the dispatch has run.

## The core

The C of this gem is in two parts, as in mruby-gpu-runtime and mruby-gpu-narray, so that the two forms of the gem, for mruby and for Spinel (mruby-gpu-runtime's [docs/spinel.md](https://github.com/yujiteshima/mruby-gpu-runtime/blob/main/docs/spinel.md)), share the first:

- **The core**, `src/core/`, with the header [`src/core/gpu_camera_core.h`](src/core/gpu_camera_core.h): opening a device or a file of recorded frames, reading a frame's luma or its colors into a new buffer of the runtime's core (`uint8`, of shape `[height, width]` or `[height, width, 3]`), the timestamps, `rewind` and `close`, with every check and message about a device, a file, a size or a time. The capture code (`v4l2_capture.c`), the clock (`frame_time.c`), the copy of the luma (`yuyv_luma.h`) and the conversion to RGB (`yuyv_rgb.c`) are part of it. It includes no mruby header, and works on the runtime's core: `src/core/` keeps a copy of the runtime's `gpu_core.h`, which CI compares with the runtime's. A function that fails returns `NULL` or `-1` (`gpu_cam_now` and `gpu_cam_timestamp`, which return a time, return NaN), and leaves the reason in the runtime's last-error record. A failure of the camera itself is `GPU_CORE_CAMERA`, which the binding raises as `GPU::Camera::Error`. At the end of a file, `gpu_cam_read_gray`, `gpu_cam_read_rgb` and `gpu_cam_read_rgb_range` return `NULL` with no failure, and `gpu_cam_at_end` tells the two apart. `gpu_cam_read_rgb_range` takes the range of the frame, and `gpu_cam_read_rgb` is the same in full range. They keep one pipeline, for both ranges, for the next frame, and `gpu_cam_shutdown`, which both bindings call when the program ends, gives it back.
- **The binding for mruby**, `src/camera.c`: it reads the arguments and the keywords `fps:`, `start:` and `range:`, wraps a frame as a `GPU::UInt8` of mruby-gpu-narray, returns `nil` at the end of a file, and raises what the core reports, with the classes and messages that `GPU::Camera` has always raised, but for three things. When the host runs out of memory, `NoMemoryError` is raised without a GC first, and its message is "Out of memory" until mruby's GC first clears it, which a full GC does, where it was "NoMemoryError". A message is cut at 1023 bytes, the size of the runtime's record, so a path of about a thousand bytes pushes out the reason that follows it, and the cut can split a UTF-8 character. And an open that fails at the device or the file leaves an object that holds no camera, which only `ObjectSpace` reaches: its methods raise `TypeError`, where it was a closed camera.
- **The binding for Spinel**, [`gpu_camera.rb`](gpu_camera.rb): the same, in Ruby, over the core's functions ([The Spinel form](#the-spinel-form)).

`GPUCameraTest::SimCamera` of `test/capi` builds the binding and the core a second time, over the simulated driver, so the tests of reading from a device run the core's code. Only the conversion to RGB is not built again: both cameras call the same one.

The CI builds the core alone, with gcc and clang, `-Wall -Werror` and no mruby include path (`Build the core alone` in mruby-gpu-runtime's docs/ci-template.md).

## Build

Add the gem to your mruby build configuration. mruby resolves mruby-gpu-runtime and mruby-gpu-narray from mgem-list with it.

```ruby
MRuby::Build.new do |conf|
  conf.toolchain :gcc
  conf.gembox 'default'
  conf.gem github: 'yujiteshima/mruby-gpu-camera', branch: 'main'
end
```

It needs the Vulkan loader and a Vulkan driver, as mruby-gpu-runtime does (`libvulkan-dev` on Debian and Raspberry Pi OS). V4L2 needs only the Linux headers that come with the C library. On another system the gem builds without the V4L2 code: `GPU::Camera.open` raises `GPU::Camera::Error`, and `GPU::Camera.open_file` works.

Building needs no shader compiler: the SPIR-V of the shader is committed as a C header. To change the shader, edit `shader/yuyv_to_rgb.comp`, run `make -C shader` with glslang 16.6.0, and commit it together with `src/core/shader/yuyv_to_rgb_spv.h`. CI makes the header again and fails if it differs from the commit, and checks it with `spirv-val`.

## The Spinel form

[Spinel](https://github.com/matz/spinel) compiles a Ruby program ahead of time into one executable. This repository is a spin package as well as an mrbgem: `spin.toml` makes it the package `gpu_camera`, and `require "gpu_camera"` loads [`gpu_camera.rb`](gpu_camera.rb), the binding for Spinel. It declares the core's functions with `ffi_func`, in `GPU::CamNative`, and defines `GPU::Camera` over them in Ruby, with the methods, the checks and the messages of the binding for mruby. spin compiles the core, `src/core/`, and never the binding for mruby. A frame is a `GPU::UInt8` of mruby-gpu-narray's package, `gpu_narray`, which brings mruby-gpu-runtime's, `gpu_runtime`. The design is mruby-gpu-runtime's [docs/spinel.md](https://github.com/yujiteshima/mruby-gpu-runtime/blob/main/docs/spinel.md).

```toml
# spin.toml of an application: mruby-gpu-narray and mruby-gpu-runtime come with it
[dependencies]
gpu_camera = { git = "https://github.com/yujiteshima/mruby-gpu-camera" }
```

```ruby
require "gpu_camera"                     # the one line that mruby does not need
cam = GPU::Camera.open_file("frames_640x480.yuyv", 640, 480, fps: 30)
frame = cam.read_gray                    # GPU::UInt8, shape [480, 640]; nil after the last frame
```

What each form has:

| | mruby | Spinel |
|---|---|---|
| `GPU::Camera.open`, `.open_file`, `.v4l2?`, `.now`, and every method of [API](#api) | Yes | Yes: the same results, errors and messages |
| `GPU::Camera.new` | NoMethodError: "undefined method 'new' for Class" | NoMethodError: "private method 'new' called for class GPU::Camera" |
| Too few arguments, or an unknown keyword | ArgumentError: "wrong number of arguments (given 2, expected 3..4)", "unknown keyword: frames" | ArgumentError, from Spinel itself: "wrong number of arguments (given 2, expected 3+)", "unknown keyword: :frames" |
| A camera that the core opened | | `GPU::Camera.wrap(klass, handle)`, `#adopt`, and the core's functions in `GPU::CamNative` |

`open` and `open_file` make the object without `new` in both forms, as the binding for mruby always has, so a subclass's own `initialize` runs in neither: a subclass of `GPU::Camera` gets its objects from `open` and `open_file`, as in mruby. An object from `dup`, `clone` or `allocate` has no camera in either form, and raises TypeError at its first use.

The two bindings give the same answers because the core decides everything but the Ruby objects: opening, reading, the times, and their checks and messages are the core's. What each binding does itself, reading Ruby's arguments in the same order and with the same messages, is written the same way in both.

For the binding of another gem, `gpu_camera.rb` lists the rules. The one that matters most: a camera whose handle is passed to a core function is held in a local, in `self` or in an argument until the call returns. `gpu_cam_read_gray()` and `gpu_cam_read_rgb_range()` make buffers, so the runtime's core may start a GC inside them, and the GC must not free the camera that the call is reading. With `GPU_CORE_GC_STRESS=1` that GC runs before every buffer, and a camera released while the switch is on is kept, closed and marked, as the runtime keeps the buffers it frees: a binding that breaks the rule gets "the camera was used after it was released" at once (`test/spinel/test/stress_test.rb`), where it would otherwise read freed memory.

[`test/spinel/`](test/spinel/README.md) holds the programs that `spin test` runs, each with the output it must print. CI runs them on lavapipe, x86-64 and arm64, with Spinel built at a pinned commit (`SPINEL_COMMIT`), and once more with the runtime's stress switch, `GPU_CORE_GC_STRESS=1`. Four of the six use only what both forms have, and run under mruby too, with and without the switch, where they must print the same bytes.

## Tests

The tests need no camera. They read `test/fixtures/frames_64x48.yuyv`, and write the larger files they need, such as two frames of 640×480, when they run. The timestamps are tested on recorded frames (`fps:` and `start:`, over a recording of 1800 frames) and on the simulated device.

```sh
mruby test/camera_test.rb     # the last line is ALL TESTS PASSED
```

Most tests read a frame as a program does, through mruby-gpu-narray: its shape, its values, a crop, a cast to `GPU::SFloat`. What `read_rgb` returns is compared with the formulas of [Color](#color), which the test script works out in exact integers. The test-only gem in `test/capi` adds what Ruby cannot reach:

- tests that read the buffer's bytes, dtype and shape below mruby-gpu-narray, through the C API of mruby-gpu-runtime. In color, that is every U with every V, and every Y with each of them, in both ranges, sizes whose rows end inside a 32-bit word, and a frame that needs more workgroups than fit in one row of a dispatch
- tests of reading from a device. `GPUCameraTest::SimCamera` is the code of `GPU::Camera`, built a second time over a simulated V4L2 driver with a simulated clock. The tests pause the program for a chosen time and check which frame each read returns, how long it waited and what its timestamp is, and what happens when the driver marks frames as damaged, refuses a buffer, stamps its buffers on another clock (and says so, or flags them as monotonic all the same, ahead of the clock or behind it), or the camera is unplugged. The simulated clock starts at an uptime of ten days, and `GPUCameraTest::SimCamera.now` reads it, so the tests check that `now - timestamp` is a frame's age.
- the benchmark of `examples/bench_luma.rb`

List it in the build configuration, after this gem, to run every test:

```ruby
conf.gem '/path/to/mruby-gpu-camera'
conf.gem '/path/to/mruby-gpu-camera/test/capi'
```

CI runs them on mruby 3.4.0 and 4.0.0, on x64 and arm64, with Mesa lavapipe, and once more with `GPU_CORE_GC_STRESS=1`, which makes the runtime's core run a GC before every buffer it makes. [docs/raspberry-pi-check.md](docs/raspberry-pi-check.md) is the check with a real camera.

## Supported cameras, devices, and known limits

**Supported cameras:**

- **Live devices:** Linux V4L2 devices delivering uncompressed YUYV (YUY2) over mmap buffers (such as USB/UVC cameras). Streaming from a real USB camera (steps 4–6 and 9 of [docs/raspberry-pi-check.md](docs/raspberry-pi-check.md), including Example 1 with a live camera) has not yet been run; live-capture behavior is tested against the simulated V4L2 driver in `test/capi/`.
- **Recorded files:** headerless raw YUYV files via `GPU::Camera.open_file` (with optional row stride) on every platform.

**Verified on:**

- **Linux x86-64 and arm64** (Ubuntu 24.04) with Mesa lavapipe (CI): mruby 3.4.0 and 4.0.0 (`test/camera_test.rb`, including `test/capi`), `spin test`, core-alone builds (`gcc` and `clang`), and `GPU_CORE_GC_STRESS=1`.
- **Raspberry Pi 5**, V3D 7.1.10.2 through Mesa's V3DV (without a camera): steps 2 and 3 of [docs/raspberry-pi-check.md](docs/raspberry-pi-check.md) ran with timestamps on 2026-12-13 (170 tests at that commit); `read_rgb` has not yet run on a Pi 5, and `examples/bench_luma.rb` has not yet been measured on one.
- **macOS**, Apple M6 (MoltenVK), `open_file` and the simulated device only: `test/camera_test.rb`, including `test/capi`, on mruby 3.4.0 and 4.0.0, and `spin test`, each also with `GPU_CORE_GC_STRESS=1`; `read_rgb` for every Y, U and V, in both ranges; and `examples/bench_luma.rb` measured above, there and in a Linux VM on the same Mac (lavapipe).

Not yet verified with a real USB camera, on NVIDIA Jetson, or on GTX 1080 Ti.

**Known limits / not yet:**

- Live device capture is Linux V4L2 only; other platforms build without V4L2 and support `open_file` only.
- Single-threaded process-wide core state: everything runs on one thread (`src/core/gpu_camera_core.h`).
- The real timestamps of a recording, kept in a file next to the frames
- `read_rgb` converts by BT.601 only, not by BT.709, and the program has to say which range a source is in (see [Color](#color))
- Formats other than YUYV (MJPEG, NV12, H.264), and Raspberry Pi camera modules (`libcamera`)
- In a build with `MRB_USE_FLOAT32`, `Float` timestamps lose sub-millisecond precision (see [Timestamps](#timestamps))

Changes are recorded in [CHANGELOG.md](CHANGELOG.md), and the `mruby/mgem-list` entry and notes are in [docs/mgem-list.md](docs/mgem-list.md).

## License

MIT
