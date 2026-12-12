# mruby-gpu-camera -- tests that need no camera: frames come from files of
# raw YUYV.
# Run: mruby test/camera_test.rb
#
# A frame's bytes, dtype and shape are read through the C API of
# mruby-gpu-runtime, by the small gem in test/capi. Those tests are skipped,
# with a line saying so, in a build that leaves that gem out. List both to run
# everything:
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

# TODO(narray#12, narray#13): GPU::UInt8 comes from mruby-gpu-narray. Until its
# pull request is merged, stand in for it with an empty subclass, which is all
# that read_gray needs: it wraps a runtime buffer in the class. The tests that
# use a frame as an array ("frames as arrays" below) then do not run.
NARRAY_HAS_UINT8 = GPU.const_defined?(:UInt8)
unless NARRAY_HAS_UINT8
  puts "NOTE GPU::UInt8 is not in this mruby-gpu-narray yet; the tests use an empty stand-in"
  class GPU::UInt8 < GPU::NArray; end
end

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
  puts "SKIP the tests of a frame's bytes, dtype and shape: this mruby was built without test/capi (see the top of this file)"
end

# ---- frames as arrays ----
# What a program does with a frame, through mruby-gpu-narray.
if NARRAY_HAS_UINT8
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
  as_float = crop.cast_to(GPU::SFloat)
  assert_equal("a crop cast to SFloat", [GPU::SFloat, [32, 32], rows[8][16].to_f, rows[39][47].to_f],
               [as_float.class, as_float.shape, as_float[0, 0], as_float[31, 31]])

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
else
  puts "NOTE the tests of frames as arrays did not run: they need GPU::UInt8 from mruby-gpu-narray"
end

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

$generated.each { |path| File.delete(path) }

# ---- summary ----
puts
puts "#{$pass + $fail} tests, #{$pass} passed, #{$fail} failed"
puts($fail > 0 ? "SOME TESTS FAILED" : "ALL TESTS PASSED")
