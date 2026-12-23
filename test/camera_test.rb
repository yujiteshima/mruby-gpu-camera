# mruby-gpu-camera -- tests that need no camera: frames come from files of
# raw YUYV.
# Run: mruby test/camera_test.rb
#
# Most tests read a frame as a program does, through mruby-gpu-narray. Two
# groups need the small gem in test/capi:
#
# - tests that read a frame's bytes, dtype and shape below mruby-gpu-narray,
#   through the C API of mruby-gpu-runtime: they show that the buffer itself
#   is right, whatever mruby-gpu-narray makes of it
# - tests of reading from a device. GPUCameraTest::SimCamera is GPU::Camera's
#   own code over a simulated V4L2 driver with a simulated clock
#   (test/capi/src/sim_driver.c), so they run without a camera and on every
#   system.
#
# Both are skipped, with a line saying so, in a build that leaves that gem
# out. List both gems to run everything:
#
#   conf.gem '/path/to/mruby-gpu-camera'
#   conf.gem '/path/to/mruby-gpu-camera/test/capi'

$pass = 0
$fail = 0

def ok(label)
  $pass += 1
  puts "PASS #{label}"
end

def ng(label, detail)
  $fail += 1
  puts "FAIL #{label}: #{detail}"
end

def assert_true(label, cond, detail = "false")
  cond ? ok(label) : ng(label, detail)
end

def assert_equal(label, expected, actual)
  expected == actual ? ok(label) : ng(label, "expected #{expected.inspect}, got #{actual.inspect}")
end

# Passes when the block raises `klass` and the message has every one of `parts`.
def assert_raise(label, klass, *parts)
  begin
    yield
  rescue => e
    return ng(label, "expected #{klass}, got #{e.class}: #{e.message}") unless e.is_a?(klass)
    missing = parts.reject { |part| e.message.include?(part) }
    return ng(label, "the message lacks #{missing.inspect}: #{e.message}") unless missing.empty?
    return ok(label)
  end
  ng(label, "expected #{klass}, but nothing was raised")
end

# Compare two binary Strings, and say where they first differ.
def assert_bytes(label, expected, actual)
  return ok(label) if expected == actual
  return ng(label, "#{actual.size} bytes, expected #{expected.size}") if expected.size != actual.size
  i = 0
  i += 1 while expected.getbyte(i) == actual.getbyte(i)
  ng(label, "byte #{i}: expected #{expected.getbyte(i)}, got #{actual.getbyte(i)}")
end

# ---- synthetic frames ----
# The same as in test/fixtures/make_frames.rb: frame `f` of width x height as
# a binary String, Y0 U Y1 V for each pair of pixels. It is packed row by row,
# because an mruby Array holds at most 131072 elements.
def yuyv_frame(width, height, f)
  frame = ""
  height.times do |y|
    row = []
    (width / 2).times do |pair|
      x = pair * 2
      row << ((x * 3 + y * 7 + f * 31) & 255)         # Y0
      row << ((200 - pair - f) & 255)                  # U
      row << (((x + 1) * 3 + y * 7 + f * 31) & 255)    # Y1
      row << ((y * 5 + 17 + f) & 255)                  # V
    end
    frame << row.pack("C*")
  end
  frame
end

# The luma of that frame, as an Array of rows: what read_gray must return.
def luma_rows(width, height, f)
  rows = []
  height.times do |y|
    row = []
    width.times { |x| row << ((x * 3 + y * 7 + f * 31) & 255) }
    rows << row
  end
  rows
end

# The same as the bytes of the array: row after row.
def luma_frame(width, height, f)
  frame = ""
  luma_rows(width, height, f).each { |row| frame << row.pack("C*") }
  frame
end

# ---- the reference for read_rgb ----
# BT.601, as README.md ("Color") gives it, in exact integers: every factor is
# a fraction, and a result is rounded to the nearest integer, a half up, and
# clamped to 0..255. The shader computes with other numbers, the factors times
# 2^22, so the two agree only where both are right.
def clamp8(v)
  v < 0 ? 0 : (v > 255 ? 255 : v)
end

# In full range.
def rgb_of(y, u, v)
  u -= 128
  v -= 128
  [clamp8((2000 * y + 2804 * v + 1000).div(2000)),                             # Y + 1.402 V
   clamp8((1174000 * y - 404016 * u - 838396 * v + 587000).div(1174000)),      # Y - (0.202008 U + 0.419198 V) / 0.587
   clamp8((2000 * y + 3544 * u + 1000).div(2000))]                             # Y + 1.772 U
end

# In limited range: 219 steps of Y, from 16, and 224 of U and V, around 128,
# are the 255 of full range. The fractions are the formula's own, over 219,
# 224 and the thousandths of its factors; the shader's come from reduced ones.
def rgb_of_limited(y, u, v)
  y -= 16
  u -= 128
  v -= 128
  rb = 219 * 224 * 1000
  g = 219 * 224 * 587_000
  [clamp8((2 * 255 * (224 * 1000 * y + 219 * 1402 * v) + rb).div(2 * rb)),
   clamp8((2 * 255 * (224 * 587_000 * y - 219 * (202_008 * u + 419_198 * v)) + g).div(2 * g)),
   clamp8((2 * 255 * (224 * 1000 * y + 219 * 1772 * u) + rb).div(2 * rb))]
end

# What read_rgb must return for a frame of YUYV whose rows start every
# `stride` bytes: the bytes R G B of each pixel, row after row.
def rgb_frame(yuyv, width, height, stride = 2 * width, range: :full)
  limited = range == :limited
  frame = ""
  height.times do |y|
    row = []
    (width / 2).times do |pair|
      at = y * stride + pair * 4
      u = yuyv.getbyte(at + 1)
      v = yuyv.getbyte(at + 3)
      [yuyv.getbyte(at), yuyv.getbyte(at + 2)].each do |luma|
        row.concat(limited ? rgb_of_limited(luma, u, v) : rgb_of(luma, u, v))
      end
    end
    frame << row.pack("C*")
  end
  frame
end

DIR = File.dirname(__FILE__)
FIXTURE = File.join(DIR, "fixtures", "frames_64x48.yuyv")
$generated = []

# Write a file next to this script and return its path. The files are deleted
# at the end.
def write_file(name, content)
  path = File.join(DIR, name)
  File.open(path, "wb") { |file| file.write(content) }
  $generated << path
  path
end

def write_frames(name, width, height, count)
  content = ""
  count.times { |f| content << yuyv_frame(width, height, f) }
  write_file(name, content)
end

puts "device: #{GPU.info[:device]} (#{GPU.info[:backend]})"
puts "V4L2: #{GPU::Camera.v4l2? ? 'built in' : 'not on this system; devices cannot be opened'}"
puts

T = Object.const_defined?(:GPUCameraTest) ? GPUCameraTest : nil

# ---- the class ----
assert_true("GPU::Camera::Error is a StandardError", GPU::Camera::Error.ancestors.include?(StandardError))
assert_raise("GPU::Camera.new is not how a camera is made", NoMethodError) { GPU::Camera.new }

# ---- opening a file ----
cam = GPU::Camera.open_file(FIXTURE, 64, 48)
assert_true("open_file returns a GPU::Camera", cam.is_a?(GPU::Camera))
assert_equal("width is the caller's", 64, cam.width)
assert_equal("height is the caller's", 48, cam.height)
assert_true("an open camera is not closed", !cam.closed?)

# ---- reading frames ----
frame0 = cam.read_gray
frame1 = cam.read_gray
assert_true("read_gray returns a GPU::UInt8", frame0.class == GPU::UInt8, frame0.class.to_s)
assert_true("which is a GPU::NArray", frame0.is_a?(GPU::NArray))
assert_true("each frame is a new array", !frame0.equal?(frame1))
assert_true("read_gray returns nil after the last frame", cam.read_gray.nil?)
assert_true("and again", cam.read_gray.nil?)
assert_true("rewind returns the camera", cam.rewind.equal?(cam))
again = cam.read_gray
assert_true("and the first frame can be read again", again.class == GPU::UInt8)

# 640x480 is what Example 1 reads. It is 614400 bytes a frame, so it is made
# here and not committed.
VGA = write_frames("tmp_640x480.yuyv", 640, 480, 2)

if T
  assert_equal("a frame's dtype is uint8", "uint8", T.dtype(frame0))
  assert_equal("a frame's shape is [height, width]", [48, 64], T.shape(frame0))
  assert_bytes("the recorded file is what make_frames.rb writes",
               yuyv_frame(64, 48, 0) + yuyv_frame(64, 48, 1),
               File.open(FIXTURE, "rb") { |file| file.read })
  assert_bytes("frame 0 is the Y bytes, in order", luma_frame(64, 48, 0), T.bytes(frame0))
  assert_bytes("frame 1 is the Y bytes, in order", luma_frame(64, 48, 1), T.bytes(frame1))
  assert_bytes("frame 0 is unchanged after frame 1 was read", luma_frame(64, 48, 0), T.bytes(frame0))
  assert_bytes("the frame after rewind is frame 0", luma_frame(64, 48, 0), T.bytes(again))

  vga = GPU::Camera.open_file(VGA, 640, 480)
  2.times do |f|
    frame = vga.read_gray
    assert_equal("640x480, frame #{f}: shape", [480, 640], T.shape(frame))
    assert_bytes("640x480, frame #{f}: the Y bytes, in order", luma_frame(640, 480, f), T.bytes(frame))
  end
  assert_true("640x480: nil after the two frames", vga.read_gray.nil?)
  vga.close

  # Widths that are not a multiple of 16 (the NEON loop takes 16 pixels at a
  # time), the smallest frame, and a frame that is taller than wide.
  [[50, 3], [2, 1], [18, 5], [16, 40]].each do |width, height|
    name = "#{width}x#{height}"
    small = GPU::Camera.open_file(write_frames("tmp_#{name}.yuyv", width, height, 1), width, height)
    frame = small.read_gray
    assert_equal("#{name}: shape", [height, width], T.shape(frame))
    assert_bytes("#{name}: the Y bytes, in order", luma_frame(width, height, 0), T.bytes(frame))
    small.close
  end
else
  puts
  puts "SKIP the tests of a frame's bytes, dtype and shape, and of reading from a simulated device: this mruby was built without test/capi (see the top of this file)"
end

# ---- frames as arrays ----
# What a program does with a frame, through mruby-gpu-narray.
rows = luma_rows(64, 48, 0)
assert_equal("frame.shape is [height, width]", [48, 64], frame0.shape)
assert_equal("frame.ndim", 2, frame0.ndim)
assert_equal("frame.size", 64 * 48, frame0.size)
assert_equal("frame.to_a is the Y bytes, row by row", rows, frame0.to_a)
assert_equal("frame[y, x] is one pixel", rows[5][7], frame0[5, 7])
assert_equal("frame[y, true] is one row", rows[47], frame0[47, true].to_a)
total = 0
rows.each { |row| row.each { |v| total += v } }
assert_equal("frame.sum", total, frame0.sum)

crop = frame0[8...40, 16...48]
assert_equal("a crop keeps the class and has its own shape", [GPU::UInt8, [32, 32]], [crop.class, crop.shape])
assert_equal("a crop is those pixels", rows[8...40].map { |row| row[16...48] }, crop.to_a)
as_float = GPU::SFloat.cast(crop)
assert_equal("a crop cast to SFloat is two-dimensional", [GPU::SFloat, [32, 32], rows[8][16].to_f, rows[39][47].to_f],
             [as_float.class, as_float.shape, as_float[0, 0], as_float[31, 31]])
assert_equal("cast_to does the same", as_float.to_a, crop.cast_to(GPU::SFloat).to_a)
scaled = as_float / 255
assert_true("the SFloat can be scaled to 0..1", (scaled[0, 0] - rows[8][16] / 255.0).abs < 1e-6, scaled[0, 0].to_s)
flat = frame0.reshape(64 * 48)
assert_equal("reshape to one dimension keeps the order", [GPU::UInt8, [64 * 48], rows.flatten],
             [flat.class, flat.shape, flat.to_a])
assert_equal("frame 0 is unchanged by all of this", rows, frame0.to_a)

# The first steps of Example 1: a 640x480 frame, cropped to 256x256.
vga = GPU::Camera.open_file(VGA, 640, 480)
vga.read_gray
frame = vga.read_gray
vga.close
rows = luma_rows(640, 480, 1)
assert_equal("640x480: frame.shape", [480, 640], frame.shape)
center = frame[112...368, 192...448]
assert_equal("640x480: the 256x256 centre", [[256, 256], rows[112...368].map { |row| row[192...448] }],
             [center.shape, center.to_a])

# ---- timestamps ----
# The clock of a device's timestamps: CLOCK_MONOTONIC, in seconds.
t_first = GPU::Camera.now
assert_true("GPU::Camera.now is a Float", t_first.is_a?(Float), t_first.class.to_s)
backwards = 0
last = t_first
1000.times do
  t = GPU::Camera.now
  backwards += 1 if t < last
  last = t
end
assert_equal("GPU::Camera.now never goes back in 1000 calls", 0, backwards)
wall = Time.now
nil while Time.now - wall < 0.05
elapsed = GPU::Camera.now - last
assert_true("GPU::Camera.now counts seconds: 0.05 s of wall time is 0.05 s on it", elapsed >= 0.045 && elapsed < 5.0, elapsed.to_s)

# A recording carries no times: without fps, its frames have none.
untimed = GPU::Camera.open_file(FIXTURE, 64, 48)
assert_equal("a camera has no timestamp before its first frame", [nil, nil], [untimed.timestamp, untimed.timestamp_source])
untimed.read_gray
assert_equal("a recording opened without fps: no timestamp after a frame either", [nil, nil],
             [untimed.timestamp, untimed.timestamp_source])
untimed.close

# With fps, frame n is at start + n / fps, and start is 0 unless given.
timed = GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30)
assert_equal("a recording with fps: no timestamp before its first frame", [nil, nil], [timed.timestamp, timed.timestamp_source])
timed_frame0 = timed.read_gray
assert_equal("fps: 30: frame 0 is at 0.0, and the time is computed from fps", [0.0, :fps], [timed.timestamp, timed.timestamp_source])
assert_true("the timestamp is a Float", timed.timestamp.is_a?(Float))
assert_equal("reading the timestamp does not change the frame", luma_rows(64, 48, 0), timed_frame0.to_a)
timed.read_gray
assert_equal("fps: 30: frame 1 is at 1 / 30 s", 1 / 30.0, timed.timestamp)
assert_equal("the timestamp can be read twice", 1 / 30.0, timed.timestamp)
assert_true("after the last frame read_gray returns nil", timed.read_gray.nil?)
assert_equal("and the timestamp is still the last frame's", [1 / 30.0, :fps], [timed.timestamp, timed.timestamp_source])
timed.rewind
assert_equal("rewind alone does not change it", 1 / 30.0, timed.timestamp)
timed.read_gray
assert_equal("the frame after rewind is frame 0 again, at 0.0", 0.0, timed.timestamp)
timed.close
assert_equal("the timestamp is still known after close", [0.0, :fps], [timed.timestamp, timed.timestamp_source])

from = GPU::Camera.open_file(FIXTURE, 64, 48, fps: 29.97, start: 1234.5)
from.read_gray
assert_equal("start: 1234.5: frame 0 is at 1234.5", 1234.5, from.timestamp)
from.read_gray
assert_equal("and frame 1 at 1234.5 + 1 / 29.97", 1234.5 + 1 / 29.97, from.timestamp)
from.close

# A recording as long as a run of Example 3: a minute at 30 frames/s, of
# small frames. Each time follows from the frame's number, so the last one is
# as exact as the first; added up frame by frame, 1 / 30 would drift.
long_path = write_frames("tmp_16x2_long.yuyv", 16, 2, 1)
one = File.open(long_path, "rb") { |file| file.read }
File.open(long_path, "wb") { |file| 1800.times { file.write(one) } }
long = GPU::Camera.open_file(long_path, 16, 2, fps: 30, start: 5000.25)
wrong = []
not_later = 0
previous = nil
count = 0
while long.read_gray
  t = long.timestamp
  wrong << [count, t] if t != 5000.25 + count / 30.0
  not_later += 1 if previous && t <= previous
  previous = t
  count += 1
end
long.close
assert_equal("1800 recorded frames were read", 1800, count)
assert_true("each is at exactly start + n / fps", wrong.empty?, wrong[0, 3].inspect)
assert_equal("and later than the one before", 0, not_later)
assert_equal("the last is at start + 1799 / 30 s", 5000.25 + 1799 / 30.0, previous)

# What Example 3 does with them: samples of another sensor, 200 a second on
# the same clock, and for each frame the sample nearest to it.
sample_times = []
200.times { |i| sample_times << 1000.0 + i / 200.0 }
lidar = GPU::Camera.open_file(long_path, 16, 2, fps: 30, start: 1000.0)
nearest = []
7.times do
  lidar.read_gray
  best = 0
  sample_times.each_with_index { |t, i| best = i if (t - lidar.timestamp).abs < (sample_times[best] - lidar.timestamp).abs }
  nearest << best
end
lidar.close
assert_equal("frames at 30 a second against samples at 200 a second: the nearest sample to each frame",
             [0, 7, 13, 20, 27, 33, 40], nearest)

# The stride is still the fourth argument, before the keywords.
stride_path = write_file("tmp_stride_18x1.yuyv", ("\x10\x80" * 18 + "\xEE" * 12) * 2)
with_stride = GPU::Camera.open_file(stride_path, 18, 1, 48, fps: 15, start: 2.0)
with_stride.read_gray
with_stride.read_gray
assert_equal("a stride and fps together: frame 1 is at 2.0 + 1 / 15", [2.0 + 1 / 15.0, [1, 18]],
             [with_stride.timestamp, [with_stride.height, with_stride.width]])
with_stride.close
explicit = GPU::Camera.open_file(FIXTURE, 64, 48, fps: nil, start: nil)
explicit.read_gray
assert_equal("fps: nil is the same as no fps", nil, explicit.timestamp)
explicit.close

assert_raise("fps: 0", ArgumentError, "open_file", "fps: 0", "0.001 to 1e+06") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 0) }
assert_raise("a negative fps", ArgumentError, "fps") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: -30) }
assert_raise("an fps that is not a number", ArgumentError, "fps") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 0.0 / 0.0) }
assert_raise("an fps past the limit", ArgumentError, "fps", "1e+06") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 2_000_000) }
# Values with which start + n / fps is no longer a time of each frame's own:
# 1 / fps overflows, or is lost in a start too large for a double.
assert_raise("an fps so small that 1 / fps is infinite", ArgumentError, "fps: 1e-308") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 1e-308) }
assert_raise("an fps under a frame in 1000 seconds", ArgumentError, "fps") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 0.0009) }
assert_raise("a start so large that the frames after it are at the same time", ArgumentError, "start: 1e+17", "within 1e+09") do
  GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30, start: 1e17)
end
assert_raise("a start at which a double no longer holds microseconds", ArgumentError, "start: 1e+10") do
  GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30, start: 1e10)
end
assert_raise("a start as far before zero", ArgumentError, "start") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30, start: -1e10) }
assert_raise("a start that is not a number", ArgumentError, "start") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30, start: 0.0 / 0.0) }
[[0.001, 0.0, 1000.0], [1_000_000, 0.0, 0.000001], [30, 1e9, 1e9 + 1 / 30.0], [30, -1e9, -1e9 + 1 / 30.0]].each do |fps, start, second|
  edge = GPU::Camera.open_file(FIXTURE, 64, 48, fps: fps, start: start)
  edge.read_gray
  first = edge.timestamp
  edge.read_gray
  assert_equal("fps: #{fps}, start: #{start}, the limits: frames 0 and 1 are at their own times", [start, second], [first, edge.timestamp])
  assert_equal("and the step between them is 1 / fps to the microsecond", (1_000_000.0 / fps).round, ((edge.timestamp - first) * 1_000_000).round)
  edge.close
end
# A recording so long that its last frame is past the largest time: 3.4
# million frames of 2x1 at a frame in 1000 seconds, from the largest start.
huge_path = write_file("tmp_2x1_huge.yuyv", "")
chunk = "\x10\x80\x10\x80" * 100_000
File.open(huge_path, "wb") { |file| 34.times { file.write(chunk) } }
assert_raise("a recording whose last frame would be past 2**32 seconds", ArgumentError, "tmp_2x1_huge.yuyv", "3400000 frames", "4.29497e+09") do
  GPU::Camera.open_file(huge_path, 2, 1, fps: 0.001, start: 1e9)
end
fits = GPU::Camera.open_file(huge_path, 2, 1, fps: 0.001, start: 0.0)
fits.read_gray
assert_equal("the same recording from 0.0 fits", 0.0, fits.timestamp)
fits.close
failures = 0
1200.times do
  begin
    GPU::Camera.open_file(huge_path, 2, 1, fps: 0.001, start: 1e9)
  rescue ArgumentError
    failures += 1
  end
end
check = GPU::Camera.open_file(FIXTURE, 64, 48)
assert_true("1200 opens refused for their times leave no file open", failures == 1200 && check.read_gray.shape == [48, 64])
check.close
assert_raise("an fps that is a String", TypeError) { GPU::Camera.open_file(FIXTURE, 64, 48, fps: "30") }
assert_raise("a start that is not finite", ArgumentError, "start", "within") { GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30, start: 1.0 / 0.0) }
assert_raise("start without fps", ArgumentError, "start", "fps") { GPU::Camera.open_file(FIXTURE, 64, 48, start: 10.0) }
assert_raise("a keyword that open_file does not have", ArgumentError, "rate") { GPU::Camera.open_file(FIXTURE, 64, 48, rate: 30) }
assert_raise("a file that does not exist, with fps", GPU::Camera::Error, "No such file") do
  GPU::Camera.open_file(File.join(DIR, "no_such_file.yuyv"), 64, 48, fps: 30)
end

# ---- colors ----
# read_rgb returns the same frames as read_gray, as R, G and B.
color = GPU::Camera.open_file(FIXTURE, 64, 48)
rgb0 = color.read_rgb
rgb1 = color.read_rgb
assert_equal("read_rgb returns a GPU::UInt8 of [height, width, 3]", [GPU::UInt8, [48, 64, 3], 3, 48 * 64 * 3],
             [rgb0.class, rgb0.shape, rgb0.ndim, rgb0.size])
assert_true("each color frame is a new array", !rgb0.equal?(rgb1))
assert_true("read_rgb returns nil after the last frame", color.read_rgb.nil? && color.read_rgb.nil?)
assert_true("and so does read_gray", color.read_gray.nil?)
color.rewind
rgb_again = color.read_rgb
fixture = yuyv_frame(64, 48, 0)
pixel = rgb_of(fixture.getbyte(5 * 128 + 14), fixture.getbyte(5 * 128 + 13), fixture.getbyte(5 * 128 + 15))
assert_equal("rgb[y, x, true] is the red, green and blue of one pixel", pixel, rgb0[5, 7, true].to_a)
assert_equal("after rewind it is frame 0 again", rgb0.to_a, rgb_again.to_a)
color.close
assert_raise("read_rgb on a closed camera raises", GPU::Camera::Error, "the camera is closed") { color.read_rgb }

# Colors with their Y, U and V: the nearest that 8 bits hold, which is a step
# off a pure color (red needs V = 255.5). Then Y, U and V that ask for less
# than 0 and more than 255, and four whose exact B or G is a half: 28.5,
# 231.5, 81.5 and 118.5.
known = [
  ["black",                 [0, 128, 128],   [0, 0, 0]],
  ["white",                 [255, 128, 128], [255, 255, 255]],
  ["neutral gray",          [128, 128, 128], [128, 128, 128]],
  ["red",                   [76, 85, 255],   [254, 0, 0]],
  ["green",                 [150, 44, 21],   [0, 255, 1]],
  ["blue",                  [29, 255, 107],  [0, 0, 254]],
  ["yellow",                [226, 1, 149],   [255, 255, 1]],
  ["cyan",                  [179, 171, 1],   [1, 255, 255]],
  ["magenta",               [105, 212, 235], [255, 0, 254]],
  ["everything at 255",     [255, 255, 255], [255, 121, 255]],
  ["everything at 0",       [0, 0, 0],       [0, 135, 0]],
  ["a B of 28.5",           [250, 3, 128],   [250, 255, 29]],
  ["a B of 231.5",          [10, 253, 128],  [10, 0, 232]],
  ["a G of 81.5",           [100, 78, 178],  [170, 82, 11]],
  ["a G of 118.5",          [100, 178, 78],  [30, 119, 189]],
]
# One row of them, two equal pixels each, and a second row the other way round.
bytes = []
known.each { |_, yuv, _| y, u, v = yuv; bytes << y << u << y << v }
known.reverse.each { |_, yuv, _| y, u, v = yuv; bytes << y << u << y << v }
swatches = GPU::Camera.open_file(write_file("tmp_colors.yuyv", bytes.pack("C*")), 2 * known.size, 2)
rows = swatches.read_rgb.to_a
swatches.close
known.each_with_index do |(name, yuv, expected), i|
  back = known.size - 1 - i
  assert_equal("#{name}: Y, U and V of #{yuv.inspect} are the RGB #{expected.inspect}", [expected] * 5,
               [rgb_of(*yuv), rows[0][2 * i], rows[0][2 * i + 1], rows[1][2 * back], rows[1][2 * back + 1]])
end

# The two pixels of a pair have their own Y and share U and V.
pair_path = write_file("tmp_pair.yuyv", [40, 90, 200, 160].pack("C*"))
assert_equal("the two pixels of a pair share U and V", [[rgb_of(40, 90, 160), rgb_of(200, 90, 160)]],
             GPU::Camera.open_file(pair_path, 2, 1).read_rgb.to_a)

if T
  assert_equal("a color frame's dtype is uint8", "uint8", T.dtype(rgb0))
  assert_equal("a color frame's shape is [height, width, 3]", [48, 64, 3], T.shape(rgb0))
  assert_bytes("frame 0 in color", rgb_frame(yuyv_frame(64, 48, 0), 64, 48), T.bytes(rgb0))
  assert_bytes("frame 1 in color", rgb_frame(yuyv_frame(64, 48, 1), 64, 48), T.bytes(rgb1))

  # Every pair of U and V, each with a Y of 30 and one of 227. For every pair,
  # one of the two keeps each of R, G and B inside 0..255, and Y is only added,
  # so this frame shows any rounding that is off, whatever the Y.
  chroma = ""
  256.times do |u|
    row = []
    256.times { |v| row << 30 << u << 227 << v }
    chroma << row.pack("C*")
  end
  all = GPU::Camera.open_file(write_file("tmp_chroma_512x256.yuyv", chroma), 512, 256)
  assert_bytes("every U with every V, exactly", rgb_frame(chroma, 512, 256), T.bytes(all.read_rgb))
  all.close

  # A frame is written as 32-bit words, and three bytes a pixel do not fill
  # them: the rows of a frame 2, 6, 18, 50 or 514 pixels wide end inside a
  # word, so a word has bytes of two rows, and the last word of 2, 30, 90,
  # 150 and 1542 pixels is half full. Each frame is read 20 times: two
  # invocations that wrote to one word would not agree every time.
  [[2, 1], [6, 5], [18, 5], [50, 3], [4, 3], [16, 40], [514, 3]].each do |width, height|
    name = "#{width}x#{height}"
    yuyv = yuyv_frame(width, height, 0)
    small = GPU::Camera.open_file(write_file("tmp_#{name}_color.yuyv", yuyv), width, height)
    expected = rgb_frame(yuyv, width, height)
    frame = small.read_rgb
    assert_equal("#{name} in color: shape", [height, width, 3], T.shape(frame))
    assert_bytes("#{name} in color", expected, T.bytes(frame))
    different = 0
    20.times { small.rewind; different += 1 if T.bytes(small.read_rgb) != expected }
    assert_equal("#{name} in color, read 20 times: always the same", 0, different)
    small.close
  end

  vga = GPU::Camera.open_file(VGA, 640, 480)
  vga.read_gray
  frame = vga.read_rgb
  assert_equal("640x480 in color: shape", [480, 640, 3], T.shape(frame))
  assert_bytes("640x480 in color", rgb_frame(yuyv_frame(640, 480, 1), 640, 480), T.bytes(frame))
  vga.close

  # 4096x4098 pixels take 65568 workgroups, and lavapipe and V3D allow 65535
  # in x. Of 17 different rows, so that a row in the wrong place shows.
  rows = []
  17.times do |y|
    row = []
    2048.times { |i| row << ((i * 3 + y * 40) & 255) << ((i + y * 9) & 255) << ((i * 5 + y) & 255) << ((200 - i * 3 - y * 7) & 255) }
    rows << row.pack("C*")
  end
  huge = write_file("tmp_4096x4098.yuyv", "")
  File.open(huge, "wb") { |file| 4098.times { |y| file.write(rows[y % 17]) } }
  colors = rows.map { |row| rgb_frame(row, 4096, 1) }
  expected = ""
  4098.times { |y| expected << colors[y % 17] }
  large = GPU::Camera.open_file(huge, 4096, 4098)
  assert_bytes("4096x4098 in color, more workgroups than fit in one row of 65535", expected, T.bytes(large.read_rgb))
  large.close
  expected = nil
end

# Padded rows, and a stride that is not a whole number of words.
[[18, 5, 48], [6, 5, 16], [6, 5, 13]].each do |width, height, stride|
  yuyv = yuyv_frame(width, height, 0)
  file = ""
  height.times { |y| file << yuyv[y * width * 2, width * 2] << "\xEE" * (stride - width * 2) }
  padded = GPU::Camera.open_file(write_file("tmp_padded_#{width}x#{height}_#{stride}.yuyv", file), width, height, stride)
  assert_equal("#{width}x#{height} in color, a row every #{stride} bytes: without the padding",
               rgb_frame(yuyv, width, height), padded.read_rgb.to_a.flatten.pack("C*"))
  padded.close
end

# Each read takes the next frame, whichever of the two it is, with that
# frame's time.
four = write_frames("tmp_16x2_four.yuyv", 16, 2, 4)
turns = GPU::Camera.open_file(four, 16, 2, fps: 30, start: 7.0)
seen = []
[:read_gray, :read_rgb, :read_rgb, :read_gray].each_with_index do |read, f|
  frame = turns.send(read).to_a.flatten.pack("C*")
  expected = read == :read_gray ? luma_frame(16, 2, f) : rgb_frame(yuyv_frame(16, 2, f), 16, 2)
  seen << [frame == expected, turns.timestamp, turns.timestamp_source]
end
assert_equal("read_gray and read_rgb in turn: each returns the next frame, with its own time",
             (0..3).map { |f| [true, 7.0 + f / 30.0, :fps] }, seen)
assert_equal("the end of the file for both, and the time of the last frame stays", [nil, nil, 7.0 + 3 / 30.0],
             [turns.read_rgb, turns.read_gray, turns.timestamp])
turns.rewind
assert_equal("after rewind read_rgb returns frame 0", [rgb_frame(yuyv_frame(16, 2, 0), 16, 2), 7.0],
             [turns.read_rgb.to_a.flatten.pack("C*"), turns.timestamp])
turns.close

# The conversion is recorded and runs with the batch: read_rgb does not wait
# for the GPU, and what the program does with the frame joins the same batch.
GPU.sync
lazy = GPU::Camera.open_file(FIXTURE, 64, 48)
first = lazy.read_rgb
assert_equal("read_rgb records the conversion and does not run it", 1, GPU.pending)
second = lazy.read_rgb
assert_equal("nor does the next read, which uploads another frame", 2, GPU.pending)
lazy.rewind
gray = lazy.read_gray
assert_equal("nor does read_gray, which needs no dispatch", 2, GPU.pending)
as_float = GPU::SFloat.cast(first)
assert_true("an operation on the frame waits with it", GPU.pending > 2, GPU.pending.to_s)
assert_equal("the first pixel, once a value is asked for", rgb_of(0, 200, 17).map { |v| v.to_f }, as_float[0, 0, true].to_a)
assert_equal("then nothing waits any more", 0, GPU.pending)
assert_equal("and the frames are right", [rgb0.to_a, rgb1.to_a, luma_rows(64, 48, 0)], [first.to_a, second.to_a, gray.to_a])

prof = GPU.profile do
  lazy.rewind
  2.times { lazy.read_rgb }
end
assert_equal("GPU.profile shows each conversion as yuyv_to_rgb", ["yuyv_to_rgb"] * 2, prof.dispatches.map { |d| d[:label] })
assert_equal("and no wait but the one that ends the block", [:profile], prof.waits.map { |w| w[:reason] })
assert_equal("each read uploads the frame's YUYV, once", [64 * 48 * 2] * 2, prof.transfers.map { |t| t[:bytes] })

# read_rgb makes two buffers. The one with the frame's YUYV is given back when
# the conversion has run, and only the frame is left, for as long as the
# program holds it.
def buffers_in_use
  GC.start
  GPU.sync
  GPU.memory[:buffers]
end
before = buffers_in_use
20.times { lazy.rewind; lazy.read_rgb }
left = buffers_in_use - before
assert_true("20 color frames that nothing holds leave no buffers behind", left < 5, left.to_s)

GPU.sync_mode = :eager
lazy.rewind
now = lazy.read_rgb
assert_equal("with GPU.sync_mode = :eager the conversion runs at once", 0, GPU.pending)
GPU.sync_mode = :deferred
assert_equal("and gives the same", rgb0.to_a, now.to_a)
lazy.close

# ---- colors in limited range ----
# read_rgb(range: :limited) takes a frame in which Y is 16 for black and 235
# for white, and U and V are 16 to 240. Everything but the formula is as in
# full range, which is what read_rgb takes when it is not told.
both = GPU::Camera.open_file(FIXTURE, 64, 48, fps: 10)
limited0 = both.read_rgb(range: :limited)
assert_equal("range: :limited returns a GPU::UInt8 of [height, width, 3], with the frame's time", [GPU::UInt8, [48, 64, 3], 0.0, :fps],
             [limited0.class, limited0.shape, both.timestamp, both.timestamp_source])
assert_equal("frame 0 in limited range", rgb_frame(yuyv_frame(64, 48, 0), 64, 48, range: :limited), limited0.to_a.flatten.pack("C*"))
assert_equal("range: :full is what read_rgb takes without it: frame 1", [rgb1.to_a, 0.1], [both.read_rgb(range: :full).to_a, both.timestamp])
assert_equal("the end of the file, whatever the range, and the time of the last frame stays", [nil, nil, nil, 0.1],
             [both.read_rgb(range: :limited), both.read_rgb(range: :full), both.read_rgb, both.timestamp])
both.rewind
assert_equal("after rewind it is frame 0 again", [limited0.to_a, 0.0], [both.read_rgb(range: :limited).to_a, both.timestamp])
both.close
assert_raise("range: :limited on a closed camera raises", GPU::Camera::Error, "the camera is closed") { both.read_rgb(range: :limited) }

# Colors with their Y, U and V in limited range. A Y below 16 or above 235 is
# not taken as 16 or 235: it is blacker than black or whiter than white, which
# shows where U and V bring a color back into 0..255.
known = [
  ["black",                        [16, 128, 128],  [0, 0, 0]],
  ["white",                        [235, 128, 128], [255, 255, 255]],
  ["neutral gray",                 [126, 128, 128], [128, 128, 128]],
  ["a step above black",           [17, 128, 128],  [1, 1, 1]],
  ["a step below white",           [234, 128, 128], [254, 254, 254]],
  ["red",                          [81, 90, 240],   [254, 0, 0]],
  ["green",                        [145, 54, 34],   [0, 255, 1]],
  ["blue",                         [41, 240, 110],  [0, 0, 255]],
  ["yellow",                       [210, 16, 146],  [255, 255, 0]],
  ["cyan",                         [170, 166, 16],  [1, 255, 255]],
  ["magenta",                      [106, 202, 222], [255, 0, 254]],
  ["a Y of 0",                     [0, 128, 128],   [0, 0, 0]],
  ["a Y of 15",                    [15, 128, 128],  [0, 0, 0]],
  ["a Y of 236",                   [236, 128, 128], [255, 255, 255]],
  ["a Y of 255",                   [255, 128, 128], [255, 255, 255]],
  ["a Y of 0 with a red V",        [0, 128, 160],   [32, 0, 0]],
  ["a Y of 16 with that V",        [16, 128, 160],  [51, 0, 0]],
  ["a Y of 255 with a cyan V",     [255, 128, 90],  [218, 255, 255]],
  ["a Y of 235 with that V",       [235, 128, 90],  [194, 255, 255]],
  ["the lowest legal Y, U and V",  [16, 16, 16],    [0, 135, 0]],
  ["the highest",                  [235, 240, 240], [255, 120, 255]],
  ["everything at 0",              [0, 0, 0],       [0, 136, 0]],
  ["everything at 255",            [255, 255, 255], [255, 125, 255]],
  ["the darkest Y, U and V at 255", [0, 255, 255],  [184, 0, 238]],
  ["the brightest, U and V at 0",  [255, 0, 0],     [74, 255, 20]],
]
bytes = []
known.each { |_, yuv, _| y, u, v = yuv; bytes << y << u << y << v }
known.reverse.each { |_, yuv, _| y, u, v = yuv; bytes << y << u << y << v }
swatches = GPU::Camera.open_file(write_file("tmp_colors_limited.yuyv", bytes.pack("C*")), 2 * known.size, 2)
rows = swatches.read_rgb(range: :limited).to_a
swatches.close
known.each_with_index do |(name, yuv, expected), i|
  back = known.size - 1 - i
  assert_equal("limited range: #{name}: Y, U and V of #{yuv.inspect} are the RGB #{expected.inspect}", [expected] * 5,
               [rgb_of_limited(*yuv), rows[0][2 * i], rows[0][2 * i + 1], rows[1][2 * back], rows[1][2 * back + 1]])
end

# The 24 inputs whose exact G is nearest to a half, of all 2^24: Y, U, V and G.
# No G is a half; these are off one by a millionth at most, so arithmetic that
# is a little off gets one of them wrong: one more or one less in a factor of
# the shader that matters for any input, 21 bits, or 32-bit floats.
nearest_g = [
  [144, 14, 159, 168], [71, 14, 159, 83],    [217, 14, 159, 253], [34, 242, 97, 2],     [107, 242, 97, 87],   [180, 242, 97, 172],
  [64, 82, 206, 10],   [137, 82, 206, 95],   [210, 82, 206, 180], [41, 174, 50, 75],    [114, 174, 50, 160],  [187, 174, 50, 245],
  [130, 150, 253, 22], [203, 150, 253, 107], [48, 106, 3, 148],   [121, 106, 3, 233],   [207, 219, 255, 84],  [44, 37, 1, 171],
  [141, 151, 208, 72], [214, 151, 208, 157], [37, 105, 48, 98],   [110, 105, 48, 183],  [103, 173, 95, 110],  [75, 83, 161, 60],
]
bytes = []
nearest_g.each { |y, u, v, _| bytes << y << u << y << v }
hard = GPU::Camera.open_file(write_file("tmp_nearest_g.yuyv", bytes.pack("C*")), 2 * nearest_g.size, 1)
row = hard.read_rgb(range: :limited).to_a[0]
hard.close
assert_equal("limited range: the 24 G nearest to a half are rounded to the right side", nearest_g.map { |_, _, _, g| [g, g] },
             (0...nearest_g.size).map { |i| [row[2 * i][1], row[2 * i + 1][1]] })
assert_equal("and the formula in this script gives the same", nearest_g.map { |_, _, _, g| g },
             nearest_g.map { |y, u, v, _| rgb_of_limited(y, u, v)[1] })
assert_equal("limited range: the two pixels of a pair share U and V", [[rgb_of_limited(40, 90, 160), rgb_of_limited(200, 90, 160)]],
             GPU::Camera.open_file(pair_path, 2, 1).read_rgb(range: :limited).to_a)

if T
  assert_equal("a color frame in limited range: dtype and shape", ["uint8", [48, 64, 3]], [T.dtype(limited0), T.shape(limited0)])

  # R depends on Y and V alone, and B on Y and U. This frame has every Y with
  # every U and every V, so it shows every R and every B there is.
  luma = ""
  256.times do |c|
    row = []
    128.times { |i| row << 2 * i << c << 2 * i + 1 << c }
    luma << row.pack("C*")
  end
  all = GPU::Camera.open_file(write_file("tmp_luma_256x256.yuyv", luma), 256, 256)
  assert_bytes("limited range: every Y with every U and every V, exactly", rgb_frame(luma, 256, 256, range: :limited),
               T.bytes(all.read_rgb(range: :limited)))
  all.rewind
  assert_bytes("and the same frame in full range", rgb_frame(luma, 256, 256), T.bytes(all.read_rgb))
  all.close

  # And every U with every V, which G needs, with the two Y of the frame above.
  all = GPU::Camera.open_file(File.join(DIR, "tmp_chroma_512x256.yuyv"), 512, 256)
  assert_bytes("limited range: every U with every V, exactly", rgb_frame(chroma, 512, 256, range: :limited),
               T.bytes(all.read_rgb(range: :limited)))
  all.close

  [[2, 1], [6, 5], [18, 5], [50, 3], [514, 3], [640, 480]].each do |width, height|
    yuyv = yuyv_frame(width, height, 0)
    small = GPU::Camera.open_file(write_file("tmp_#{width}x#{height}_limited.yuyv", yuyv), width, height)
    assert_bytes("#{width}x#{height} in limited range", rgb_frame(yuyv, width, height, range: :limited),
                 T.bytes(small.read_rgb(range: :limited)))
    small.close
  end
end
[[18, 5, 48], [6, 5, 13]].each do |width, height, stride|
  padded = GPU::Camera.open_file(File.join(DIR, "tmp_padded_#{width}x#{height}_#{stride}.yuyv"), width, height, stride)
  assert_equal("#{width}x#{height} in limited range, a row every #{stride} bytes: without the padding",
               rgb_frame(yuyv_frame(width, height, 0), width, height, range: :limited),
               padded.read_rgb(range: :limited).to_a.flatten.pack("C*"))
  padded.close
end

# The range is that of one read, not a setting of the camera.
turns = GPU::Camera.open_file(four, 16, 2, fps: 30, start: 7.0)
frames = (0..3).map { |f| yuyv_frame(16, 2, f) }
seen = [turns.read_rgb(range: :limited), turns.read_rgb, turns.read_gray, turns.read_rgb(range: :limited)]
assert_equal("each read is in the range it is given, and takes the next frame",
             [rgb_frame(frames[0], 16, 2, range: :limited), rgb_frame(frames[1], 16, 2), luma_frame(16, 2, 2),
              rgb_frame(frames[3], 16, 2, range: :limited)],
             seen.map { |frame| frame.to_a.flatten.pack("C*") })
assert_equal("with that frame's time", 7.0 + 3 / 30.0, turns.timestamp)
turns.close

# Any other range: raises before the camera is looked at. It uses no frame up,
# makes no buffer, and leaves the timestamp.
wrong_ranges = [
  [:wide,      ArgumentError, "must be :full or :limited, got :wide"],
  [:Limited,   ArgumentError, "must be :full or :limited, got :Limited"],
  [:"16-235",  ArgumentError, "must be :full or :limited, got :\"16-235\""],
  ["limited",  TypeError,     "must be a Symbol, :full or :limited, got String"],
  ["full",     TypeError,     "must be a Symbol, :full or :limited, got String"],
  [nil,        TypeError,     "must be a Symbol, :full or :limited, got nil"],
  [true,       TypeError,     "must be a Symbol, :full or :limited, got true"],
  [1,          TypeError,     "must be a Symbol, :full or :limited, got Integer"],
  [[:limited], TypeError,     "must be a Symbol, :full or :limited, got Array"],
]
strict = GPU::Camera.open_file(FIXTURE, 64, 48, fps: 10, start: 3.0)
strict.read_gray
GC.start
GPU.sync
buffers = GPU.memory[:buffers]
wrong_ranges.each do |range, error, message|
  assert_raise("range: #{range.inspect}", error, "GPU::Camera#read_rgb: range: #{message}") { strict.read_rgb(range: range) }
end
assert_raise("a range without its keyword", ArgumentError, "wrong number of arguments") { strict.read_rgb(:limited) }
assert_raise("a keyword that read_rgb does not have", ArgumentError, "unknown keyword", "fps") { strict.read_rgb(fps: 30) }
assert_equal("none of them recorded a dispatch, made a buffer or changed the timestamp", [0, true, 3.0],
             [GPU.pending, GPU.memory[:buffers] <= buffers, strict.timestamp])
assert_equal("nor used a frame up: the next read returns frame 1",
             [rgb_frame(yuyv_frame(64, 48, 1), 64, 48, range: :limited), 3.0 + 1 / 10.0],
             [strict.read_rgb(range: :limited).to_a.flatten.pack("C*"), strict.timestamp])
assert_raise("at the end of the file a wrong range raises too", ArgumentError, "got :wide") { strict.read_rgb(range: :wide) }
assert_raise("of either kind", TypeError, "got String") { strict.read_rgb(range: "limited") }
assert_true("and a right one returns nil", strict.read_rgb(range: :limited).nil?)
strict.close
assert_raise("on a closed camera a wrong range comes first", ArgumentError, "got :wide") { strict.read_rgb(range: :wide) }

# Both ranges wait in one batch.
GPU.sync
lazy = GPU::Camera.open_file(FIXTURE, 64, 48)
first = lazy.read_rgb(range: :limited)
second = lazy.read_rgb
assert_equal("a read in each range: both conversions wait in the batch", 2, GPU.pending)
assert_equal("and are right when a value is asked for", [limited0.to_a, rgb1.to_a, 0], [first.to_a, second.to_a, GPU.pending])
prof = GPU.profile do
  lazy.rewind
  lazy.read_rgb(range: :limited)
  lazy.read_rgb(range: :full)
end
assert_equal("GPU.profile shows one dispatch for each, yuyv_to_rgb, one wait, and one upload for each",
             [["yuyv_to_rgb"] * 2, [:profile], [64 * 48 * 2] * 2],
             [prof.dispatches.map { |d| d[:label] }, prof.waits.map { |w| w[:reason] }, prof.transfers.map { |t| t[:bytes] }])
before = buffers_in_use
20.times { lazy.rewind; lazy.read_rgb(range: :limited) }
left = buffers_in_use - before
assert_true("20 frames in limited range that nothing holds leave no buffers behind", left < 5, left.to_s)
GPU.sync_mode = :eager
lazy.rewind
now = lazy.read_rgb(range: :limited)
assert_equal("with GPU.sync_mode = :eager this conversion runs at once too", 0, GPU.pending)
GPU.sync_mode = :deferred
assert_equal("and gives the same", limited0.to_a, now.to_a)
lazy.close

# ---- closing ----
assert_true("close returns nil", cam.close.nil?)
assert_true("a closed camera says so", cam.closed?)
assert_true("close can be called twice", cam.close.nil?)
assert_equal("width is still known after close", 64, cam.width)
assert_raise("read_gray on a closed camera raises", GPU::Camera::Error, "closed") { cam.read_gray }
assert_raise("rewind on a closed camera raises", GPU::Camera::Error, "closed") { cam.rewind }

# ---- files that cannot be frames ----
short = write_file("tmp_short.yuyv", "\x10\x80" * 50)
assert_raise("a file shorter than one frame", GPU::Camera::Error,
             "tmp_short.yuyv", "100 bytes", "64x48", "6144 bytes each") do
  GPU::Camera.open_file(short, 64, 48)
end
partial = write_file("tmp_partial.yuyv", "\x10\x80" * (64 * 48 + 500))
assert_raise("a file that ends inside its second frame", GPU::Camera::Error, "7144 bytes", "64x48") do
  GPU::Camera.open_file(partial, 64, 48)
end
assert_raise("the recorded file opened with the wrong size", GPU::Camera::Error, "12288 bytes", "640x480") do
  GPU::Camera.open_file(FIXTURE, 640, 480)
end
empty = write_file("tmp_empty.yuyv", "")
assert_raise("an empty file", GPU::Camera::Error, "0 bytes") { GPU::Camera.open_file(empty, 64, 48) }
missing = File.join(DIR, "no_such_file.yuyv")
assert_raise("a file that does not exist", GPU::Camera::Error, "no_such_file.yuyv", "No such file") do
  GPU::Camera.open_file(missing, 64, 48)
end

assert_raise("a directory", GPU::Camera::Error, "not a regular file") { GPU::Camera.open_file(DIR, 64, 48) }

# A failed open_file closes the file at once, not when the GC finds the
# object: more failures than a process may have open files, then a success.
failures = 0
1200.times do
  begin
    GPU::Camera.open_file(short, 64, 48)
  rescue GPU::Camera::Error => e
    failures += 1 if e.message.include?("100 bytes")
  end
end
assert_equal("1200 failed open_file calls all report the file's size", 1200, failures)
after = GPU::Camera.open_file(FIXTURE, 64, 48)
assert_true("and a file can still be opened after them", after.read_gray.shape == [48, 64])
after.close

# ---- a recording with padded rows ----
# A device whose rows are longer than 2 * width (bytesperline) records them
# with the padding; open_file takes that stride as a fourth argument.
padded = ""
rows = luma_rows(18, 5, 0)
rows.each do |row|
  bytes = []
  row.each { |y| bytes << y << 0x80 }
  12.times { bytes << 0xEE }
  padded << bytes.pack("C*")
end
padded_path = write_file("tmp_padded_18x5.yuyv", padded + padded)
cam48 = GPU::Camera.open_file(padded_path, 18, 5, 48)
assert_equal("a stride of 48 bytes for 18 pixels: the luma, without the padding", rows, cam48.read_gray.to_a)
assert_true("and the second frame, then nil", cam48.read_gray.shape == [5, 18] && cam48.read_gray.nil?)
cam48.close
assert_raise("the same file without the stride", GPU::Camera::Error, "480 bytes") do
  GPU::Camera.open_file(padded_path, 18, 5)
end
assert_raise("a stride shorter than the row", ArgumentError, "stride") { GPU::Camera.open_file(padded_path, 18, 5, 34) }

# ---- a read that raises does not use the frame up ----
# Here GPU::UInt8 is not an array class for a moment, so read_gray cannot
# make the frame.
keep = GPU::Camera.open_file(FIXTURE, 64, 48, fps: 30, start: 7.0)
keep.read_gray
keep.read_gray
keep.rewind
real_uint8 = GPU::UInt8
GPU.send(:remove_const, :UInt8)
assert_raise("read_gray without GPU::UInt8", NameError, "GPU::UInt8") { keep.read_gray }
assert_raise("read_rgb without GPU::UInt8", NameError, "GPU::UInt8") { keep.read_rgb }
GPU.const_set(:UInt8, Class.new)
assert_raise("read_gray with a GPU::UInt8 that is not an array class", TypeError, "GPU::UInt8") { keep.read_gray }
assert_raise("read_rgb with a GPU::UInt8 that is not an array class", TypeError, "GPU::UInt8") { keep.read_rgb }
GPU.send(:remove_const, :UInt8)
GPU.const_set(:UInt8, real_uint8)
GPU.pool_limit = 0      # no freed buffer to take again,
GPU.memory_limit = 1    # and no new one can be made
assert_raise("read_gray without device memory", GPU::OutOfMemoryError) { keep.read_gray }
assert_raise("read_rgb without device memory", GPU::OutOfMemoryError) { keep.read_rgb }
assert_raise("read_rgb in limited range without device memory", GPU::OutOfMemoryError) { keep.read_rgb(range: :limited) }
GPU.memory_limit = nil
GPU.pool_limit = nil
assert_equal("and the timestamp is still that of the last frame returned", 7.0 + 1 / 30.0, keep.timestamp)
assert_equal("the next read still returns frame 0", luma_rows(64, 48, 0), keep.read_gray.to_a)
assert_equal("with frame 0's timestamp", 7.0, keep.timestamp)
assert_equal("and read_rgb frame 1, with its own", [rgb1.to_a, 7.0 + 1 / 30.0], [keep.read_rgb.to_a, keep.timestamp])
keep.close

# ---- sizes that cannot be YUYV ----
assert_raise("an odd width", ArgumentError, "even width") { GPU::Camera.open_file(FIXTURE, 63, 48) }
assert_raise("a width of 0", ArgumentError) { GPU::Camera.open_file(FIXTURE, 0, 48) }
assert_raise("a negative height", ArgumentError) { GPU::Camera.open_file(FIXTURE, 64, -1) }
assert_raise("a width past the limit", ArgumentError) { GPU::Camera.open_file(FIXTURE, 16386, 48) }
assert_raise("a size that is not an Integer", TypeError) { GPU::Camera.open_file(FIXTURE, "64", 48) }
assert_raise("an odd width for a device", ArgumentError, "even width") { GPU::Camera.open("/dev/video0", 641, 480) }

# ---- devices ----
# No camera is needed for these: the device does not exist, or is not one.
no_device = "/dev/video-that-does-not-exist"
if GPU::Camera.v4l2?
  assert_raise("a device that does not exist", GPU::Camera::Error, no_device, "No such file") do
    GPU::Camera.open(no_device, 640, 480)
  end
  assert_raise("a device that is not a camera", GPU::Camera::Error, "/dev/null", "not a V4L2 device") do
    GPU::Camera.open("/dev/null", 640, 480)
  end
else
  assert_raise("a device on a system without V4L2", GPU::Camera::Error, no_device, "V4L2", "open_file") do
    GPU::Camera.open(no_device, 640, 480)
  end
end

# ---- reading from a device, against a simulated driver ----
if T
  PERIOD = 33_333   # microseconds: the simulated camera gives 30 frames/s

  # A new simulated camera with these settings, opened, and closed again at
  # the end. One at a time: the driver's state is global.
  def with_sim(settings = {}, width = 64, height = 48)
    T.sim_reset
    settings.each { |name, value| T.sim_set(name.to_s, value) }
    cam = T::SimCamera.open("simulated", width, height)
    begin
      yield cam
    ensure
      cam.close
    end
  end

  # Read a frame, and say which one it was and what the read cost:
  # [frame number, microseconds waited, the frame's age at return counted from
  # its start, the age of the newest complete good frame when the read began
  # (nil if there was none)]. `read` is read_gray or read_rgb: the simulated
  # camera's chroma is 0x80, so every color is a gray, and R is Y.
  def sim_read(cam, read = :read_gray)
    before = T.sim_state
    frame = cam.send(read)
    after = T.sim_state
    corner = read == :read_rgb ? frame[0, 0, 0] : frame[0, 0]      # pixel (0, 0) is the frame number, mod 256
    started = (after[:now] - after[:t0]) / after[:period]          # the newest frame that has started
    k = started - ((started - corner) & 255)
    newest = before[:last_good_done]
    newest_age = newest < 0 ? nil : before[:now] - (before[:t0] + newest * before[:period] + before[:transfer])
    [k, after[:now] - before[:now], after[:now] - (after[:t0] + k * after[:period]), newest_age]
  end

  # -- the frames themselves --
  with_sim do |cam|
    assert_equal("sim: the size is the driver's", [64, 48], [cam.width, cam.height])
    frame = cam.read_gray
    expected = []
    48.times { |y| row = []; 64.times { |x| row << ((y * 3 + x * 5) & 255) }; expected << row }
    assert_equal("sim: a frame from a device is a GPU::UInt8 of its luma", [GPU::UInt8, [48, 64], expected],
                 [frame.class, frame.shape, frame.to_a])
    T.sim_pause(2000)
    reads = []
    4.times { reads << sim_read(cam); T.sim_pause(2000) }
    assert_equal("sim: a reader faster than the camera gets every frame, in order", [1, 2, 3, 4], reads.map { |r| r[0] })
    assert_true("sim: and waits less than a frame period for each", reads.all? { |r| r[1] < PERIOD }, reads.inspect)
  end
  with_sim({ width: 50, height: 5, stride: 164 }) do |cam|
    expected = []
    5.times { |y| row = []; 50.times { |x| row << ((y * 3 + x * 5) & 255) }; expected << row }
    assert_equal("sim: rows padded by the driver (164 bytes for 50 pixels)", expected, cam.read_gray.to_a)
  end
  with_sim({ width: 320, height: 240 }, 640, 480) do |cam|
    assert_equal("sim: a driver that chooses another size", [320, 240, [240, 320]],
                 [cam.width, cam.height, cam.read_gray.shape])
  end

  # -- timestamps --
  # The simulated driver stamps a buffer as uvcvideo does by default: with the
  # start of its frame, on the monotonic clock. That clock starts at an uptime
  # of ten days, so the times are as large as on a machine that has been up
  # for a while, and SimCamera.now reads it, as GPU::Camera.now reads the
  # real one.
  def sim_frame_start_us(k)
    state = T.sim_state
    state[:t0] + k * state[:period]
  end

  def sim_frame_start(k)
    state = T.sim_state
    (state[:t0] + k * state[:period]) / 1_000_000.0
  end

  with_sim do |cam|
    assert_equal("sim: no timestamp before the first frame", [nil, nil], [cam.timestamp, cam.timestamp_source])
    k0, = sim_read(cam)
    assert_equal("sim: the timestamp of a frame is the driver's: the start of that frame, in seconds",
                 [sim_frame_start(k0), :driver], [cam.timestamp, cam.timestamp_source])
    assert_true("sim: it is a Float", cam.timestamp.is_a?(Float))
    assert_true("sim: the simulated clock is ten days up", cam.timestamp > 864_000.0 && cam.timestamp < 864_010.0, cam.timestamp.to_s)
    assert_equal("sim: at that uptime the timestamp is the frame's start to the exact microsecond",
                 sim_frame_start_us(k0), (cam.timestamp * 1_000_000).round)
    assert_equal("sim: now reads the clock of the timestamps", T.sim_state[:now] / 1_000_000.0, T::SimCamera.now)
    age = T::SimCamera.now - cam.timestamp
    assert_true("sim: so now - timestamp is the frame's age: 25 ms, the time it took to arrive", age >= 0.025 && age < 0.0251, age.to_s)
    stamps = [cam.timestamp]
    numbers = [k0]
    ages = []
    4.times do
      T.sim_pause(2000)
      numbers << sim_read(cam)[0]
      stamps << cam.timestamp
      ages << T::SimCamera.now - cam.timestamp
    end
    assert_true("sim: a reader faster than the camera: every frame is 25 ms old by now - timestamp",
                ages.all? { |a| a >= 0.025 && a < 0.0252 }, ages.inspect)
    assert_equal("sim: a reader faster than the camera: each timestamp is its own frame's", numbers.map { |k| sim_frame_start(k) }, stamps)
    steps = []
    4.times { |i| steps << ((stamps[i + 1] - stamps[i]) * 1_000_000).round }
    assert_equal("sim: and they are one frame period apart, to the microsecond", [PERIOD] * 4, steps)

    T.sim_pause(500_000)
    k, = sim_read(cam)
    age = T::SimCamera.now - cam.timestamp
    assert_equal("sim: after a pause of 0.5 s frames were dropped, and the timestamp is that of the frame returned",
                 [true, sim_frame_start(k)], [k > numbers.last + 10, cam.timestamp])
    assert_true("sim: which started 25 ms before read_gray returned", age >= 0.025 && age < 0.026, age.to_s)

    T.sim_set("fail_copy", 1)
    T.sim_pause(2 * PERIOD)
    assert_raise("sim: a read that raises", GPU::OutOfMemoryError, "simulated") { cam.read_gray }
    assert_equal("sim: leaves the timestamp of the last frame returned", sim_frame_start(k), cam.timestamp)
    k_after, = sim_read(cam)
    assert_equal("sim: and the next frame has its own", [true, sim_frame_start(k_after)], [k_after > k, cam.timestamp])
    cam.close
    assert_equal("sim: the timestamp is still known after close", [sim_frame_start(k_after), :driver],
                 [cam.timestamp, cam.timestamp_source])
  end
  with_sim({ bad_frame: 3 }) do |cam|
    sim_read(cam)
    T.sim_pause(3 * PERIOD + 15_000)
    k, = sim_read(cam)
    assert_equal("sim: frames 1 and 2 good, 3 bad: the timestamp is frame 2's", [2, sim_frame_start(2)], [k, cam.timestamp])
  end
  with_sim({ stall_after: 0 }) do |cam|
    sim_read(cam)
    assert_raise("sim: no frame within the deadline", GPU::Camera::Error, "no frame within 5000 ms") { cam.read_gray }
    assert_equal("sim: leaves the timestamp of frame 0", [sim_frame_start(0), :driver], [cam.timestamp, cam.timestamp_source])
  end
  # A driver whose timestamps are on another clock: the frame is stamped with
  # the monotonic clock when it is taken from the driver. That is after the
  # frame was complete, and before read_gray returns.
  with_sim({ no_monotonic: 1 }) do |cam|
    2.times do |i|
      T.sim_pause(2 * PERIOD) if i == 1
      before = T.sim_state[:now]
      k, = sim_read(cam)
      state = T.sim_state
      complete = state[:t0] + k * state[:period] + state[:transfer]
      at = (cam.timestamp * 1_000_000).round
      assert_equal("sim: timestamps not on the monotonic clock, read #{i}: the source is the host's clock", :host, cam.timestamp_source)
      assert_true("sim: and the time is when the frame was taken: after it was complete, during the read",
                  at >= complete && at >= before && at <= state[:now], [complete, before, at, state[:now]].inspect)
    end
  end

  # A buffer flagged as carrying a timestamp copied from elsewhere: not the
  # monotonic clock either.
  with_sim({ copy_flag: 1 }) do |cam|
    before = T.sim_state[:now]
    sim_read(cam)
    at = (cam.timestamp * 1_000_000).round
    assert_equal("sim: timestamps flagged as copied: the source is the host's clock, and the time is during the read",
                 [:host, true], [cam.timestamp_source, at >= before && at <= T.sim_state[:now]])
  end
  # A driver that flags its timestamps as monotonic but stamps with the date:
  # uvcvideo does, when its `clock` parameter is set to realtime. The flag is
  # not believed for a time that is ahead of the clock, and the frame is
  # treated as one without a timestamp, also when it is judged old.
  date = 1_765_000_000 * 1_000_000   # microseconds: a day in December 2025
  with_sim({ ts_offset_us: date }) do |cam|
    before = T.sim_state[:now]
    k, = sim_read(cam)
    state = T.sim_state
    at = (cam.timestamp * 1_000_000).round
    assert_equal("sim: timestamps of the date, flagged as monotonic: the source is the host's clock", :host, cam.timestamp_source)
    assert_true("sim: and the time is when the frame was taken, not the date",
                at >= state[:t0] + k * state[:period] + state[:transfer] && at >= before && at <= state[:now],
                [before, at, state[:now]].inspect)
    age = T::SimCamera.now - cam.timestamp
    assert_true("sim: so now - timestamp is a small age, not 56 years", age >= 0.0 && age < 0.001, age.to_s)
    T.sim_pause(500_000)
    _, waited, age, = sim_read(cam)
    assert_true("sim: after a pause of 0.5 s the old frames are not returned: it waits for one that is 25 ms old",
                waited > 20_000 && age < 26_000, [waited, age].inspect)
    assert_equal("sim: which is stamped by the host's clock too", :host, cam.timestamp_source)
    T.sim_pause(2 * PERIOD)
    _, waited, = sim_read(cam)
    assert_true("sim: and after a short pause it does not wait", waited < 1000, waited.to_s)
  end
  with_sim({ ts_zero: 1 }) do |cam|
    before = T.sim_state[:now]
    sim_read(cam)
    at = (cam.timestamp * 1_000_000).round
    assert_equal("sim: timestamps of zero, flagged as monotonic: the host's clock, not 0.0",
                 [:host, true], [cam.timestamp_source, at >= before && at <= T.sim_state[:now]])
  end
  with_sim({ ts_offset_us: 2_000_000 }) do |cam|
    sim_read(cam)
    assert_equal("sim: a timestamp 2 s ahead of the clock is not believed", :host, cam.timestamp_source)
  end
  with_sim({ ts_offset_us: 500_000 }) do |cam|
    k, = sim_read(cam)
    assert_equal("sim: one 0.5 s ahead is: a driver's clock may be read a little differently",
                 [:driver, sim_frame_start_us(k) + 500_000], [cam.timestamp_source, (cam.timestamp * 1_000_000).round])
  end
  # A driver whose timestamps are behind the clock. A timestamp that is behind
  # may be that of a frame that waited for the program. But a frame that
  # arrived while read_gray waited for it has not waited, so if its timestamp
  # is more than 2 s and 10 frame periods behind, the driver's clock is behind:
  # the timestamp is not believed, then and for the frames after it, and the
  # frames are treated as ones without a timestamp.
  hour = 3_600_000_000
  with_sim({ ts_offset_us: -hour }) do |cam|
    before = T.sim_state[:now]
    k, = sim_read(cam)
    state = T.sim_state
    at = (cam.timestamp * 1_000_000).round
    assert_equal("sim: timestamps an hour behind the clock: the source is the host's clock", :host, cam.timestamp_source)
    assert_true("sim: and the time is when the frame was taken, not an hour ago",
                at >= state[:t0] + k * state[:period] + state[:transfer] && at >= before && at <= state[:now],
                [before, at, state[:now]].inspect)
    T.sim_pause(2 * PERIOD)
    k2, waited, = sim_read(cam)
    assert_equal("sim: after a short pause the frame that waited is returned at once, by the host's clock too",
                 [k + 2, true, :host], [k2, waited < 1000, cam.timestamp_source])
    T.sim_pause(500_000)
    _, waited, age, = sim_read(cam)
    assert_true("sim: after a pause of 0.5 s the old frames are not returned: it waits for one that is 25 ms old",
                waited > 20_000 && age < 26_000 && cam.timestamp_source == :host, [waited, age, cam.timestamp_source].inspect)
    reads = []
    4.times { T.sim_pause(2000); reads << sim_read(cam)[0] }
    assert_equal("sim: a reader faster than the camera gets every frame of such a driver", [1, 1, 1], [reads[1] - reads[0], reads[2] - reads[1], reads[3] - reads[2]])
  end
  # The driver's clock is changed while the camera runs, as uvcvideo's can be.
  with_sim do |cam|
    sim_read(cam)
    T.sim_pause(2 * PERIOD)
    T.sim_set("ts_offset_us", -hour)
    k, waited, age, = sim_read(cam)
    assert_equal("sim: a clock that falls an hour behind while frames wait: they look old, and read_gray waits for the next, which is not believed",
                 [true, true, :host], [waited > 1000, age < 2 * PERIOD, cam.timestamp_source])
    T.sim_pause(2 * PERIOD)
    T.sim_set("ts_offset_us", 0)
    sim_read(cam)                          # frames stamped an hour behind were waiting; the next comes after a wait
    T.sim_pause(2000)
    k, = sim_read(cam)
    assert_equal("sim: when the clock is right again, the timestamps are the driver's again",
                 [:driver, sim_frame_start_us(k)], [cam.timestamp_source, (cam.timestamp * 1_000_000).round])
  end
  # With the right clock, a frame that waited keeps its timestamp, however old:
  # after 3 s away the old frames are given back by their age, and the one
  # that is returned is new. A driver with one buffer shows that the age is
  # used: the count of full buffers says nothing there.
  [4, 1].each do |buffers|
    with_sim({ reqbufs: buffers }) do |cam|
      sim_read(cam)
      T.sim_pause(3_000_000)
      k, waited, age, = sim_read(cam)
      assert_equal("sim: the right clock, #{buffers} buffer(s), 3 s away: a new frame, with the driver's timestamp",
                   [true, true, :driver, sim_frame_start_us(k)],
                   [waited > 20_000, age < 26_000, cam.timestamp_source, (cam.timestamp * 1_000_000).round])
    end
  end
  # Inside the bound a timestamp is believed. A camera of 1 frame a second
  # whose frames take 0.9 s to arrive, with timestamps 1.5 s behind: 2.4 s
  # behind when a frame is taken, inside the 10 periods.
  with_sim({ period_us: 1_000_000, transfer_us: 900_000, ts_offset_us: -1_500_000 }) do |cam|
    k, = sim_read(cam)
    assert_equal("sim: a timestamp 2.4 s behind at 1 frame a second, inside the bound of 10 periods, is the driver's",
                 [:driver, sim_frame_start_us(k) - 1_500_000], [cam.timestamp_source, (cam.timestamp * 1_000_000).round])
  end
  with_sim({ period_us: 1_000_000, transfer_us: 900_000, ts_offset_us: -9_500_000 }) do |cam|
    sim_read(cam)
    assert_equal("sim: one 10.4 s behind, past it, is not", :host, cam.timestamp_source)
  end
  # At 30 frames a second the bound is 2 s. A timestamp just inside it is
  # believed, and is then more than three frame periods old, so the frame
  # counts as old: a driver that is behind by 0.1 to 2 s gets no frame, and
  # read_gray says so. No driver is known to do that.
  with_sim({ ts_offset_us: -1_900_000 }) do |cam|
    assert_raise("sim: timestamps 1.9 s behind at 30 frames a second, just inside the bound: no frame is returned",
                 GPU::Camera::Error, "no frame within 5000 ms") { cam.read_gray }
    assert_equal("sim: and there is no timestamp", [nil, nil], [cam.timestamp, cam.timestamp_source])
  end
  with_sim({ ts_offset_us: -2_000_000 }) do |cam|
    sim_read(cam)
    assert_equal("sim: timestamps 2.0 s behind, 2.025 s when the frame is taken, just past the bound: the host's clock", :host, cam.timestamp_source)
  end

  # -- a fresh frame is returned at once, an old one is not returned --
  # The program works W on each frame. A read must not wait when a good frame
  # completed less than a frame period ago, and must never return a frame more
  # than three periods old.
  def sim_sweep(settings, quarters)
    needless = []
    old = []
    rate = {}
    quarters.each do |q|
      work = q * PERIOD / 4
      with_sim(settings) do |cam|
        sim_read(cam)
        6.times { T.sim_pause(work); sim_read(cam) }   # the frame period is learned from the first frames
        start = T.sim_state[:now]
        40.times do
          T.sim_pause(work)
          k, waited, age, newest_age = sim_read(cam)
          needless << [q, k, waited] if waited > 1000 && newest_age && newest_age < PERIOD
          old << [q, k, age] if age > 3 * PERIOD + 1000
        end
        rate[q] = 40 * 1_000_000.0 / (T.sim_state[:now] - start)
      end
    end
    [needless, old, rate]
  end

  needless, old, rate = sim_sweep({}, (4..24).to_a)   # 1 to 6 periods of work, in quarter periods
  assert_true("sim: no read waits while a fresh frame is in hand (work of 33 to 200 ms a frame)", needless.empty?, needless.inspect)
  assert_true("sim: no read returns a frame more than three periods old", old.empty?, old.inspect)
  assert_true("sim: 133 ms of work a frame gives 7.5 frames/s, not 6.0", (rate[16] - 7.5).abs < 0.1, rate[16].to_s)
  assert_true("sim: 142 ms of work a frame gives 7.0 frames/s, not 5.0", (rate[17] - 7.06).abs < 0.1, rate[17].to_s)

  with_sim do |cam|
    sim_read(cam)
    T.sim_pause(4 * PERIOD)
    k, waited, age, newest_age = sim_read(cam)
    assert_true("sim: after a pause of exactly 4 periods, the frame that just completed is returned at once",
                waited < 1000 && newest_age < PERIOD && age < 2 * PERIOD, [k, waited, age, newest_age].inspect)
  end

  waits = []
  ages = []
  34.times do |offset|
    with_sim do |cam|
      sim_read(cam)
      T.sim_pause(500_000 + offset * 1000)
      _, waited, age, = sim_read(cam)
      waits << waited
      ages << age
    end
  end
  assert_true("sim: after a pause of 0.5 s the old frames are dropped: the frame returned is 25 ms old",
              ages.all? { |a| a >= 25_000 && a < 26_000 }, ages.minmax.inspect)
  assert_true("sim: and the wait for it is 25 to 59 ms (the next frame's start, plus the transfer)",
              waits.min >= 25_000 && waits.max < 59_000 && waits.max > 50_000, waits.minmax.inspect)

  # The same without what the rule rests on.
  needless, old, = sim_sweep({ no_parm: 1 }, [4, 10, 16, 17, 22])
  assert_true("sim: a driver that does not announce its frame period: the period is learned from the frames",
              needless.empty? && old.empty?, [needless, old].inspect)
  needless, old, = sim_sweep({ period_us: 66_666, transfer_us: 50_000, parm_period_us: 33_333 }, [8, 16, 32, 34])
  assert_true("sim: a camera slower than it announces (15 frames/s, in a dark room)",
              needless.empty? && old.none? { |_, _, age| age > 3 * 66_666 + 1000 }, [needless, old].inspect)
  with_sim({ no_monotonic: 1 }) do |cam|
    sim_read(cam)
    T.sim_pause(500_000)
    _, waited, age, = sim_read(cam)
    assert_true("sim: timestamps not on the monotonic clock: after a long pause all buffers were full, so it waits",
                waited > 20_000 && age < 26_000, [waited, age].inspect)
    T.sim_pause(2 * PERIOD)
    _, waited, = sim_read(cam)
    assert_true("sim: and after a short pause it does not", waited < 1000, waited.to_s)
  end
  with_sim({ reqbufs: 2 }) do |cam|
    sim_read(cam)
    T.sim_pause(500_000)
    _, _, age, = sim_read(cam)
    assert_true("sim: a driver that gives 2 buffers", T.sim_state[:buffers] == 2 && age < 26_000, age.to_s)
  end
  with_sim({ reqbufs: 6 }) do |cam|
    sim_read(cam)
    assert_equal("sim: a driver that wants 6 buffers gets all 6 queued", [6, 6], [T.sim_state[:buffers], T.sim_state[:in_driver]])
  end

  # -- a read that raises gives the driver's frame back --
  with_sim do |cam|
    sim_read(cam)
    T.sim_set("fail_copy", 1)
    assert_raise("sim: the buffer cannot be mapped", GPU::OutOfMemoryError, "simulated") { cam.read_gray }
    assert_equal("sim: and the driver has all four buffers again", 4, T.sim_state[:in_driver])
    T.sim_pause(500_000)
    _, _, age, = sim_read(cam)
    assert_true("sim: the read after it, 0.5 s later, returns a new frame, not one of 400 ms ago", age < 26_000, age.to_s)
  end

  # -- a bad frame after a good one --
  with_sim({ bad_frame: 3 }) do |cam|
    sim_read(cam)                          # frame 0
    T.sim_pause(3 * PERIOD + 15_000)       # frames 1 and 2 are good, frame 3 is flagged as an error
    k, waited, = sim_read(cam)
    assert_equal("sim: frames 1 and 2 good, 3 bad: frame 2 is returned at once", [2, true], [k, waited < 1000])
  end
  with_sim({ bad_frame: 3, stall_after: 3 }) do |cam|
    sim_read(cam)
    T.sim_pause(3 * PERIOD + 15_000)
    k, waited, = sim_read(cam)
    assert_equal("sim: the same when the camera then stops", [2, true], [k, waited < 1000])
  end
  with_sim({ bad_frame: 1 }) do |cam|
    sim_read(cam)
    k, = sim_read(cam)
    assert_equal("sim: a bad frame alone is skipped, and the next good one returned", 2, k)
  end

  # -- the deadline --
  with_sim do |cam|
    sim_read(cam)
    T.sim_pause(10_000)
    T.sim_unplug                           # every buffer now comes straight back as an error
    start = T.sim_state[:now]
    assert_raise("sim: an unplugged camera: read_gray gives up", GPU::Camera::Error, "no frame within 5000 ms") { cam.read_gray }
    took = T.sim_state[:now] - start
    assert_true("sim: after 5 seconds", took >= 5_000_000 && took < 5_100_000, took.to_s)
  end
  with_sim({ all_short: 1 }) do |cam|
    assert_raise("sim: every frame cut short", GPU::Camera::Error, "no frame within 5000 ms", "incomplete frames were dropped") { cam.read_gray }
  end
  with_sim({ stall_after: 0 }) do |cam|
    sim_read(cam)
    start = T.sim_state[:now]
    assert_raise("sim: a camera that stops sending frames", GPU::Camera::Error, "no frame within 5000 ms") { cam.read_gray }
    took = T.sim_state[:now] - start
    assert_true("sim: after 5 seconds", took >= 5_000_000 && took < 5_100_000, took.to_s)
  end
  with_sim({ eintr_polls: 3 }) do |cam|
    assert_equal("sim: a wait interrupted by signals three times goes on", 0, sim_read(cam)[0])
  end

  # -- a buffer the driver refuses --
  with_sim do |cam|
    sim_read(cam)
    T.sim_pause(2 * PERIOD)
    T.sim_set("qbuf_fail_next", 1)
    # The errno in the libc's words, which differ: Android's bionic writes
    # EIO as "I/O error", where glibc and macOS write "Input/output error".
    assert_raise("sim: a QBUF that fails is reported, with its errno", GPU::Camera::Error,
                 "VIDIOC_QBUF: #{T.sim_qbuf_error}") { cam.read_gray }
    assert_equal("sim: once", 1, T.sim_state[:qbuf_failed])
    T.sim_pause(2 * PERIOD)
    _, _, age, = sim_read(cam)
    assert_true("sim: the reads after it go on with the buffers that are left", age < 3 * PERIOD, age.to_s)
  end

  # -- colors --
  # read_rgb takes a frame from the driver as read_gray does, in the same code,
  # so what is tested here is what it adds, and that nothing of the rest is
  # lost: which frame it returns, the timestamp, and what a failure leaves.

  # Frame k of the simulated driver, with the setting `chroma`: the YUYV that
  # fill() in test/capi/src/sim_driver.c writes, without the padding.
  def sim_yuyv(width, height, k)
    frame = ""
    height.times do |y|
      row = []
      (width / 2).times do |i|
        row << ((k + y * 3 + 10 * i) & 255) << ((7 * k + 11 * y + 13 * i) & 255)
        row << ((k + y * 3 + 10 * i + 5) & 255) << ((200 - 3 * k - 5 * y - 9 * i) & 255)
      end
      frame << row.pack("C*")
    end
    frame
  end

  with_sim({ chroma: 1 }) do |cam|
    rgb = cam.read_rgb
    assert_equal("sim: read_rgb returns a GPU::UInt8 of [height, width, 3]", [GPU::UInt8, [48, 64, 3]], [rgb.class, rgb.shape])
    assert_equal("sim: the driver has its four buffers again before the conversion has run", [4, true],
                 [T.sim_state[:in_driver], GPU.pending > 0])
    assert_equal("sim: the timestamp is the driver's, of frame 0", [sim_frame_start(0), :driver], [cam.timestamp, cam.timestamp_source])
    T.sim_pause(2000)
    rgb1 = cam.read_rgb
    assert_bytes("sim: frame 0 in color", rgb_frame(sim_yuyv(64, 48, 0), 64, 48), T.bytes(rgb))
    assert_bytes("sim: frame 1 in color", rgb_frame(sim_yuyv(64, 48, 1), 64, 48), T.bytes(rgb1))
  end
  [[50, 5, 164], [6, 5, 16]].each do |width, height, stride|
    with_sim({ chroma: 1, width: width, height: height, stride: stride }) do |cam|
      assert_bytes("sim: #{width}x#{height} in color, rows padded by the driver to #{stride} bytes",
                   rgb_frame(sim_yuyv(width, height, 0), width, height), T.bytes(cam.read_rgb))
    end
  end
  with_sim do |cam|
    reads = []
    [:read_rgb, :read_gray, :read_rgb, :read_rgb, :read_gray].each do |read|
      k, waited, = sim_read(cam, read)
      reads << [k, waited < 10 * PERIOD, cam.timestamp == sim_frame_start(k)]
      T.sim_pause(2000)
    end
    assert_equal("sim: read_rgb and read_gray in turn get every frame, in order, each with its own timestamp",
                 (0..4).map { |k| [k, true, true] }, reads)
    T.sim_pause(4 * PERIOD - 2000)
    k, waited, age, newest_age = sim_read(cam, :read_rgb)
    assert_true("sim: read_rgb returns a fresh frame at once", waited < 1000 && newest_age < PERIOD && age < 2 * PERIOD,
                [k, waited, age, newest_age].inspect)
    T.sim_pause(500_000)
    k, waited, age, = sim_read(cam, :read_rgb)
    assert_equal("sim: after a pause of 0.5 s it waits for a new one, 25 ms old, with that frame's timestamp",
                 [true, true, sim_frame_start(k)], [waited > 20_000, age >= 25_000 && age < 26_000, cam.timestamp])
  end

  # A failure after the driver's frame was taken, in the copy or in the
  # dispatch: the driver has every buffer again, and the next read goes on.
  [["fail_copy", GPU::OutOfMemoryError], ["fail_dispatch", GPU::Error]].each do |setting, error|
    with_sim do |cam|
      k, = sim_read(cam, :read_rgb)
      T.sim_pause(2 * PERIOD)
      T.sim_set(setting, 1)
      assert_raise("sim: #{setting}: read_rgb raises", error, "simulated") { cam.read_rgb }
      assert_equal("sim: #{setting}: the driver has all four buffers again, and the timestamp stays",
                   [4, sim_frame_start(k), :driver], [T.sim_state[:in_driver], cam.timestamp, cam.timestamp_source])
      T.sim_pause(500_000)
      k, _, age, = sim_read(cam, :read_rgb)
      assert_equal("sim: #{setting}: the read after it returns a new frame", [true, sim_frame_start(k)], [age < 26_000, cam.timestamp])
      before = buffers_in_use
      failures = 0
      10.times do
        T.sim_pause(PERIOD)
        T.sim_set(setting, 1)
        begin
          cam.read_rgb
        rescue error
          failures += 1
        end
      end
      left = buffers_in_use - before
      assert_true("sim: #{setting}: ten such failures leave no buffers behind", failures == 10 && left <= 0, [failures, left].inspect)
    end
  end
  with_sim do |cam|
    k, = sim_read(cam, :read_rgb)
    T.sim_pause(2 * PERIOD)
    T.sim_set("qbuf_fail_next", 1)
    assert_raise("sim: a buffer the driver refuses: the message names read_rgb", GPU::Camera::Error,
                 "GPU::Camera#read_rgb: VIDIOC_QBUF: #{T.sim_qbuf_error}") { cam.read_rgb }
    assert_equal("sim: and the timestamp stays", sim_frame_start(k), cam.timestamp)
  end
  with_sim do |cam|
    sim_read(cam, :read_rgb)
    T.sim_pause(10_000)
    T.sim_unplug
    start = T.sim_state[:now]
    assert_raise("sim: an unplugged camera: read_rgb gives up", GPU::Camera::Error, "GPU::Camera#read_rgb: ", "no frame within 5000 ms") { cam.read_rgb }
    took = T.sim_state[:now] - start
    assert_true("sim: after 5 seconds", took >= 5_000_000 && took < 5_100_000, took.to_s)
    assert_equal("sim: and leaves the timestamp of frame 0", [sim_frame_start(0), :driver], [cam.timestamp, cam.timestamp_source])
    cam.close
    assert_raise("sim: read_rgb on a closed device", GPU::Camera::Error, "the camera is closed") { cam.read_rgb }
  end

  # A frame that needs more workgroups than fit in x is dispatched in rows of
  # them. These 12 are split as they would be on a device that allows 5, or 1.
  [[5, [4, 3, 1]], [1, [1, 12, 1]]].each do |most, groups|
    with_sim({ chroma: 1, max_groups: most }) do |cam|
      rgb = nil
      prof = GPU.profile { rgb = cam.read_rgb }
      assert_equal("sim: 64x48 with at most #{most} workgroups in x", [groups], prof.dispatches.map { |d| d[:groups] })
      assert_bytes("sim: gives the same colors", rgb_frame(sim_yuyv(64, 48, 0), 64, 48), T.bytes(rgb))
      T.sim_pause(2000)
      assert_bytes("sim: and in limited range", rgb_frame(sim_yuyv(64, 48, 1), 64, 48, range: :limited), T.bytes(cam.read_rgb(range: :limited)))
    end
  end

  # -- colors in limited range --
  # What most cameras give. The range goes to the shader and nowhere else, so
  # the frame, its timestamp and the driver's buffers are as in full range.
  with_sim({ chroma: 1 }) do |cam|
    rgb = cam.read_rgb(range: :limited)
    assert_equal("sim: a frame in limited range: a GPU::UInt8 of [height, width, 3], with the driver's timestamp",
                 [GPU::UInt8, [48, 64, 3], sim_frame_start(0), :driver], [rgb.class, rgb.shape, cam.timestamp, cam.timestamp_source])
    assert_equal("sim: the driver has its four buffers again before the conversion has run", [4, true],
                 [T.sim_state[:in_driver], GPU.pending > 0])
    T.sim_pause(2000)
    before = T.sim_state
    assert_raise("sim: a wrong range", ArgumentError, "range: must be :full or :limited, got :wide") { cam.read_rgb(range: :wide) }
    assert_raise("sim: a range that is not a Symbol", TypeError, "range: must be a Symbol", "got String") { cam.read_rgb(range: "limited") }
    assert_equal("sim: neither asks the driver for a frame, waits, or changes the timestamp", [before, sim_frame_start(0)],
                 [T.sim_state, cam.timestamp])
    rgb1 = cam.read_rgb(range: :limited)
    assert_equal("sim: the next read returns the next frame", sim_frame_start(1), cam.timestamp)
    T.sim_pause(2000)
    rgb2 = cam.read_rgb(range: :full)
    assert_bytes("sim: frame 0 in limited range", rgb_frame(sim_yuyv(64, 48, 0), 64, 48, range: :limited), T.bytes(rgb))
    assert_bytes("sim: frame 1 in limited range", rgb_frame(sim_yuyv(64, 48, 1), 64, 48, range: :limited), T.bytes(rgb1))
    assert_bytes("sim: frame 2 in full range", rgb_frame(sim_yuyv(64, 48, 2), 64, 48), T.bytes(rgb2))
    T.sim_pause(500_000)
    before = T.sim_state[:now]
    cam.read_rgb(range: :limited)
    waited = T.sim_state[:now] - before
    age = T::SimCamera.now - cam.timestamp
    assert_true("sim: after a pause of 0.5 s it waits for a new frame, 25 ms old", waited > 20_000 && age >= 0.025 && age < 0.026,
                [waited, age].inspect)
  end
  with_sim({ chroma: 1, width: 50, height: 5, stride: 164 }) do |cam|
    assert_bytes("sim: 50x5 in limited range, rows padded by the driver to 164 bytes",
                 rgb_frame(sim_yuyv(50, 5, 0), 50, 5, range: :limited), T.bytes(cam.read_rgb(range: :limited)))
  end
  [["fail_copy", GPU::OutOfMemoryError], ["fail_dispatch", GPU::Error]].each do |setting, error|
    with_sim({ chroma: 1 }) do |cam|
      cam.read_rgb(range: :limited)
      T.sim_pause(2000)
      T.sim_set(setting, 1)
      assert_raise("sim: #{setting}: read_rgb(range: :limited) raises", error, "simulated") { cam.read_rgb(range: :limited) }
      assert_equal("sim: #{setting}: the driver has all four buffers again, and the timestamp stays",
                   [4, sim_frame_start(0), :driver], [T.sim_state[:in_driver], cam.timestamp, cam.timestamp_source])
      rgb = cam.read_rgb(range: :limited)
      assert_equal("sim: #{setting}: the read after it returns the next frame", sim_frame_start(2), cam.timestamp)
      assert_bytes("sim: #{setting}: in limited range", rgb_frame(sim_yuyv(64, 48, 2), 64, 48, range: :limited), T.bytes(rgb))
    end
  end
  with_sim do |cam|
    cam.close
    assert_raise("sim: range: :limited on a closed device", GPU::Camera::Error, "the camera is closed") { cam.read_rgb(range: :limited) }
  end

  # -- devices that cannot be used --
  T.sim_reset
  T.sim_set("mjpeg", 1)
  assert_raise("sim: a device that does not give YUYV", GPU::Camera::Error, "does not offer YUYV", "MJPG") { T::SimCamera.open("simulated", 64, 48) }
  T.sim_reset
  T.sim_set("interlaced", 1)
  assert_raise("sim: an interlaced source", GPU::Camera::Error, "interlaced") { T::SimCamera.open("simulated", 64, 48) }
  T.sim_reset
  T.sim_set("reqbufs", 9)
  assert_raise("sim: a driver that wants more buffers than are mapped", GPU::Camera::Error, "wants 9 buffers") { T::SimCamera.open("simulated", 64, 48) }
  T.sim_reset
  T.sim_set("buf_length", 64 * 48)
  assert_raise("sim: buffers smaller than a frame", GPU::Camera::Error, "smaller than a frame") { T::SimCamera.open("simulated", 64, 48) }
  T.sim_reset
end

$generated.each { |path| File.delete(path) }

# ---- summary ----
puts
puts "#{$pass + $fail} tests, #{$pass} passed, #{$fail} failed"
puts($fail > 0 ? "SOME TESTS FAILED" : "ALL TESTS PASSED")
