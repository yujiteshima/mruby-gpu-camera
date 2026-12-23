# The check with a camera, on a Raspberry Pi 5

CI and the tests use recorded frames and a simulated driver, and no machine in CI has a camera. This is what to run on a Raspberry Pi 5 with a USB (UVC) camera, and what to expect. Steps 2, 3 and 7 have been run on a Pi 5 without a camera (steps 2 and 3 again with the timestamps, on 2026-12-13, when there were 170 tests); the steps that need one have not.

The capture code runs in the tests against a simulated V4L2 driver (`test/capi/src/sim_driver.c`), which models the kernel's buffer queue and a UVC camera's timing. Streaming from a real device has not run anywhere yet: steps 4 to 6 are its first run.

## 1. The camera

```sh
sudo apt install -y v4l-utils
v4l2-ctl --list-devices
v4l2-ctl -d /dev/video0 --list-formats-ext | grep -A4 YUYV
```

Expect a format `'YUYV' (YUYV 4:2:2)` with the size `640x480` in its list. If `/dev/video0` is not the USB camera, use the first `/dev/video*` that `--list-devices` shows under the camera's name, in every step below. A camera has a second node (often `/dev/video1`) that carries metadata only; it is not the one.

## 2. Build

```sh
sudo apt install -y build-essential bison ruby rake git libvulkan-dev mesa-vulkan-drivers
W=~/camera-check && mkdir -p $W && cd $W
git clone --depth 1 --branch 4.0.0 https://github.com/mruby/mruby.git
git clone --branch yujiteshima/camera-capture-mrbgpu-56 https://github.com/yujiteshima/mruby-gpu-camera.git
printf '%s\n' \
  "MRuby::Build.new do |conf|" \
  "  conf.toolchain :gcc" \
  "  conf.gembox 'default'" \
  "  conf.gem '$W/mruby-gpu-camera'" \
  "  conf.gem '$W/mruby-gpu-camera/test/capi'" \
  "end" > build_config.rb
(cd mruby && MRUBY_CONFIG=$W/build_config.rb rake -j4)
cd $W/mruby-gpu-camera
M=$W/mruby/build/host/bin/mruby
```

mruby fetches mruby-gpu-runtime and mruby-gpu-narray from their `main` branches. The build must end without an error, and without a warning from `src/camera.c` or the files of `src/core/`.

## 3. The tests, without the camera

```sh
$M test/camera_test.rb | grep -v '^PASS'
```

Expect:

```
device: V3D 7.1.10.2 (Vulkan)
V4L2: built in

414 tests, 414 passed, 0 failed
ALL TESTS PASSED
```

The device's version may differ. No line may start with `SKIP`.

## 4. Frames from the camera

```sh
$M examples/capture.rb /dev/video0 640 480 60
```

Expect, with other numbers:

```
GPU device: V3D 7.1.10.2 (Vulkan)
source: /dev/video0, 640x480
frames read: 60
first read: 420.0 ms
later reads: 33.3 ms each, 30.0 frames/s
frame: GPU::UInt8, shape [480, 640]
luma: min 3, max 251, mean 97.4
centre: GPU::SFloat, shape [256, 256], mean 0.402
saved the last frame as capture.pgm
```

- `later reads` is the camera's frame period, because `read_gray` waits for the next frame: about 33 ms for 30 frames/s. Many cameras slow down to 15 frames/s or less in a dark room.
- `luma` must not be constant: `min` and `max` differ, and the mean changes when the lens is covered.
- `centre` is the 256×256 square from the middle of the frame, cut on the GPU and cast to floats in 0..1: the first steps of Example 1. Its mean is near the luma's mean divided by 255.
- Look at `capture.pgm`: it must be the camera's picture in grey, upright, not sheared and not striped. `ffmpeg -i capture.pgm capture.png` or ImageMagick's `convert capture.pgm capture.png` turns it into a PNG.

If the camera does not offer 640×480, the second line ends with `(asked for 640x480)` and shows the size the driver chose; the shape then follows that size.

## 5. Fresh frames after a pause

```sh
$M examples/latency.rb /dev/video0 640 480
```

Expect, at 30 frames/s and with other numbers:

```
after a pause of 0.0 s: read_gray took 30.1 ms
after a pause of 0.05 s: read_gray took 0.4 ms
after a pause of 0.5 s: read_gray took 41.7 ms
after a pause of 0.05 s: read_gray took 0.4 ms
after a pause of 0.5 s: read_gray took 52.3 ms
```

After 0.05 s a frame is waiting, so the read returns in a millisecond or less. After 0.5 s every buffer holds a frame that is more than three frame periods old, and `read_gray` gives them back and waits for a new one. A UVC camera starts filling a buffer only at the start of a frame, so the wait is the rest of the current frame period plus the time one frame takes to arrive: about 25 to 60 ms at 30 frames/s, and twice that at 15 frames/s. A wait of 50 ms is as expected. If the reads after both 0.5 s pauses took under a millisecond, an old frame was returned.

## 6. A recording from the same camera

```sh
v4l2-ctl -d /dev/video0 --set-fmt-video=width=640,height=480,pixelformat=YUYV \
         --stream-mmap --stream-count=3 --stream-to=/tmp/frames_640x480.yuyv
ls -l /tmp/frames_640x480.yuyv
$M examples/capture.rb /tmp/frames_640x480.yuyv 640 480 3
```

Expect a file of 1843200 bytes, `frames read: 3`, `shape [480, 640]`, and a `capture.pgm` that shows the same scene as in step 4.

## 7. Host luma against a YUYV upload

```sh
$M examples/bench_luma.rb
```

It prints three runs of this form:

```
run 1: create 0.0041, luma 0.0317, upload 0.0319
```

These are milliseconds a frame for 640×480: `luma` is what `read_gray` does, and `upload` is only the first half of the other way (the YUYV upload, before the dispatch that would take Y out on the GPU). The choice of the host holds if `luma` is not much larger than `upload`. Please report the three lines.

## 8. A node that is not a camera (optional)

```sh
$M examples/capture.rb /dev/video1
$M examples/capture.rb /dev/null
```

Expect `GPU::Camera::Error`, with `not a video capture device` for the camera's metadata node and `not a V4L2 device` for `/dev/null`.

## 9. Timestamps

```sh
cat /sys/module/uvcvideo/parameters/clock /sys/module/uvcvideo/parameters/hwtimestamps
$M examples/timestamps.rb /dev/video0 640 480 10
```

Expect, at 30 frames/s and with other numbers:

```
CLOCK_MONOTONIC
0
source: /dev/video0, 640x480
frame 0: timestamp 5231.482913 s, 31.61 ms old when read_gray returned
frame 1: timestamp 5231.516244 s, 33.33 ms after the last, 31.52 ms old when read_gray returned
frame 2: timestamp 5231.549577 s, 33.33 ms after the last, 31.48 ms old when read_gray returned
...
the timestamps come from: :driver
```

- The first two lines are uvcvideo's settings. The numbers below are for these, the defaults: with `hwtimestamps` at 1 the driver replaces the time of a frame's first data with one worked out from the camera's clock, and the ages differ.
- The last line must say `:driver`. `:host` means the driver's timestamp was not usable as a time on `CLOCK_MONOTONIC`: the buffers are not flagged as monotonic, or they are flagged and the time is zero, ahead of the clock (as with uvcvideo's `clock` set to realtime), or seconds behind it. Please report the camera, the two settings and the output of `v4l2-ctl -d /dev/video0 --all`.
- `:driver` alone does not show that the clock is the right one: the ages do. Every age, the first frame's too, must be positive and under two frame periods: about 25 to 60 ms at 30 frames/s. The first read takes longer than the others, because the camera starts, but the frame it returns is a new one. An age that is negative, or longer than two frame periods, means the timestamp and `GPU::Camera.now` are not the same clock, or the driver stamps another moment of the frame. Please report the lines.
- A run that ends with `no frame within 5000 ms` and prints no frame can mean timestamps that are behind the clock by a part of a second to 2 seconds: every frame then counts as old.
- The steps are the frame period, 33.3 ms at 30 frames/s, each within a millisecond or so of it. This loop does nothing between reads, so no frame is skipped.

The timestamps have run only against the simulated driver so far, where a buffer is stamped with the start of its frame; this step is their first run with a camera.

## 10. Color

```sh
cat > /tmp/color.rb <<'EOF'
cam = GPU::Camera.open("/dev/video0", 640, 480)
30.times { cam.read_gray }                          # let the exposure settle
[:limited, :full].each do |range|
  rgb = cam.read_rgb(range: range)
  puts "#{range}: #{rgb.class}, shape #{rgb.shape.inspect}, timestamp from #{cam.timestamp_source.inspect}"
  File.open("/tmp/#{range}.ppm", "wb") do |file|
    file.write("P6\n#{cam.width} #{cam.height}\n255\n")
    rgb.to_a.each { |row| file.write(row.flatten.pack("C*")) }
  end
end
luma = cam.read_gray
puts "luma: min #{luma.min}, max #{luma.max}"
EOF
$M /tmp/color.rb
```

Expect, with other numbers:

```
limited: GPU::UInt8, shape [480, 640, 3], timestamp from :driver
full: GPU::UInt8, shape [480, 640, 3], timestamp from :driver
luma: min 17, max 233
```

- The last line shows the camera's range. Run it with something black and a bright lamp in the picture. A `min` near 16 and a `max` near 235 mean limited range, and `min` 0 and `max` 255 full range. Give that one to `read_rgb` ([README.md](../README.md#color)).
- Look at `/tmp/limited.ppm` and `/tmp/full.ppm`, two frames one after the other (`ffmpeg -i /tmp/limited.ppm /tmp/limited.png` turns one into a PNG). In the picture of the camera's own range, black must be black, white must be white, red things red and blue things blue. For a camera that gives limited range, `full.ppm` is the same scene but flat: its black is a dark gray.
- Please report the camera, the two numbers, and the `Quantization` line of `v4l2-ctl -d /dev/video0 --get-fmt-video`, which is what the driver says about the range.

`read_rgb` has run only against recordings and the simulated driver so far.
