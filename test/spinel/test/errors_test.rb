# Every error that the bindings raise, and those of the core that they pass
# on: class and message, in the order the checks come. mruby runs this program
# too and must print the same bytes, so the two bindings raise the same errors
# (README.md in test/spinel).
#
# Left out, because they differ by system and not by form: the message of a
# device that cannot be opened (V4L2 on Linux, none elsewhere), and a NaN for
# fps: or start:, which C prints as "nan" or "-nan".
require "gpu_camera" if RUBY_ENGINE == "spinel"

# The error that the block raises, or "nothing raised".
def raises
  yield
  puts "nothing raised"
rescue StandardError => e
  puts "#{e.class}: #{e.message}"
end

# The block prints a value; if it raises instead, the error is printed. Each
# block prints its own value: a helper that inspected the values of all its
# blocks did not compile in Spinel (README.md in test/spinel).
def check
  yield
rescue StandardError => e
  puts "#{e.class}: #{e.message}"
end

def yuyv_frame(width, height, t)
  out = String.new    # a literal is frozen in Spinel
  y = 0
  while y < height
    row = []
    x = 0
    while x < width
      row << ((x * 7 + y * 13 + t * 29) & 255) << 200 << (((x + 1) * 7 + y * 13 + t * 29) & 255) << 60
      x += 2
    end
    out << row.pack("C*")
    y += 1
  end
  out
end

def write_file(path, bytes)
  File.open(path, "wb") { |f| f.write(bytes) }
end

path = "tmp_spinel_errors.yuyv"
write_file(path, yuyv_frame(8, 4, 0) + yuyv_frame(8, 4, 1))
missing = "tmp_spinel_missing.yuyv"

puts "== the path"
raises { GPU::Camera.open_file(nil, 8, 4) }
raises { GPU::Camera.open_file(123, 8, 4) }
raises { GPU::Camera.open_file(:frames, 8, 4) }
raises { GPU::Camera.open_file("tmp_spinel\0.yuyv", 8, 4) }

puts "== the size: read as mruby reads an Integer"
raises { GPU::Camera.open_file(path, "8", 4) }
raises { GPU::Camera.open_file(path, nil, 4) }
raises { GPU::Camera.open_file(path, 8, :four) }
check { puts(GPU::Camera.open_file(path, 8.9, 4.5).width.inspect) }
raises { GPU::Camera.open_file(path, 2**64, 4) }
raises { GPU::Camera.open_file(path, -(2**64), 4) }
raises { GPU::Camera.open_file(path, 1.0e30, 4) }
raises { GPU::Camera.open_file(path, 0.0 / 0.0, 4) }
raises { GPU::Camera.open_file(path, 8, 1.0 / 0.0) }
raises { GPU::Camera.open_file(path, 8, -1.0 / 0.0) }

puts "== the size: what YUYV allows"
raises { GPU::Camera.open_file(path, 0, 4) }
raises { GPU::Camera.open_file(path, 1, 4) }
raises { GPU::Camera.open_file(path, 7, 4) }
raises { GPU::Camera.open_file(path, 16386, 4) }
raises { GPU::Camera.open_file(path, 8, 0) }
raises { GPU::Camera.open_file(path, 8, -4) }
raises { GPU::Camera.open_file(path, 8, 16385) }
raises { GPU::Camera.open_file(path, 7, 0) }

puts "== the stride"
raises { GPU::Camera.open_file(path, 8, 4, nil) }
raises { GPU::Camera.open_file(path, 8, 4, "16") }
raises { GPU::Camera.open_file(path, 8, 4, 15) }
raises { GPU::Camera.open_file(path, 8, 4, 65537) }
check { puts(GPU::Camera.open_file(path, 8, 4, 16.9).height.inspect) }
raises { GPU::Camera.open_file(path, 8, 4, 2**64) }

puts "== the times"
raises { GPU::Camera.open_file(path, 8, 4, start: 1) }
raises { GPU::Camera.open_file(path, 8, 4, fps: nil, start: 1) }
check { puts(GPU::Camera.open_file(path, 8, 4, fps: nil, start: nil).timestamp.inspect) }
raises { GPU::Camera.open_file(path, 8, 4, fps: "30") }
raises { GPU::Camera.open_file(path, 8, 4, fps: :thirty) }
raises { GPU::Camera.open_file(path, 8, 4, fps: true) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 30, start: "1") }
raises { GPU::Camera.open_file(path, 8, 4, fps: 0) }
raises { GPU::Camera.open_file(path, 8, 4, fps: -30) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 0.0009) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 2000000) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 1.0 / 0.0) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 2**64) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 30, start: 1.0e10) }
raises { GPU::Camera.open_file(path, 8, 4, fps: 30, start: -1.0 / 0.0) }
check { puts(GPU::Camera.open_file(path, 8, 4, fps: 0.001, start: 1000000000).timestamp_source.inspect) }

puts "== which comes first"
raises { GPU::Camera.open_file(nil, "8", 4) }
raises { GPU::Camera.open_file(path, "8", 7) }
raises { GPU::Camera.open_file(path, 7, 4, "16") }
raises { GPU::Camera.open_file(path, 7, 4, fps: "30") }
raises { GPU::Camera.open_file(path, 8, 4, 2, start: 1) }
raises { GPU::Camera.open_file(path, 8, 4, 2, fps: "30") }
raises { GPU::Camera.open_file(missing, 8, 4, start: 1) }
raises { GPU::Camera.open_file(path, 8, 4, fps: "30", start: "1") }
raises { GPU::Camera.open_file(path, 8, 4, fps: 0, start: "1") }
raises { GPU::Camera.open_file(path, 8, 4, fps: 0, start: 1.0e10) }
raises { GPU::Camera.open_file(missing, 8, 4, fps: 30, start: 1.0e10) }
raises { GPU::Camera.open_file(missing, 7, 4) }

puts "== too many arguments"
# The other arguments are good: mruby 3.4.0 converts them before it counts
# them, and 4.0.0 counts them first (README.md in test/spinel).
raises { GPU::Camera.open_file(path, 8, 4, 16, 1) }
raises { GPU::Camera.open_file(path, 8, 4, 16, 1, 2, fps: 30) }

puts "== the file"
raises { GPU::Camera.open_file(missing, 8, 4) }
raises { GPU::Camera.open_file(".", 8, 4) }
empty = "tmp_spinel_empty.yuyv"
write_file(empty, "")
raises { GPU::Camera.open_file(empty, 8, 4) }
short = "tmp_spinel_short.yuyv"
write_file(short, yuyv_frame(8, 4, 0)[0, 50])
raises { GPU::Camera.open_file(short, 8, 4) }
raises { GPU::Camera.open_file(path, 16, 16) }
raises { GPU::Camera.open_file(path, 8, 4, 24) }
check { puts(GPU::Camera.open_file(path, 8, 4, 32).height.inspect) }
check { puts(GPU::Camera.open_file(path, 8, 4, fps: 0.001, start: -1000000000).timestamp_source.inspect) }

puts "== a file that shrinks while it is open"
# It shrinks before the first read, so that no frame of it is in stdio's
# buffer, whose size differs between C libraries.
shrinks = "tmp_spinel_shrinks.yuyv"
two_frames = yuyv_frame(8, 4, 0) + yuyv_frame(8, 4, 1)
write_file(shrinks, two_frames)
cam = GPU::Camera.open_file(shrinks, 8, 4, fps: 10)
write_file(shrinks, "")
raises { cam.read_gray }
raises { cam.read_rgb }
check { puts(cam.timestamp.inspect) }
write_file(shrinks, yuyv_frame(8, 4, 0)[0, 10])
raises { cam.read_gray }
raises { cam.read_rgb }
puts "it grows again: frame 0 was not used up"
write_file(shrinks, two_frames)
check { puts(cam.read_gray.to_a[0].inspect) }
check { puts((cam.timestamp * 1000).round.inspect) }
check { puts(cam.read_gray.to_a[0].inspect) }
check { puts((cam.timestamp * 1000).round.inspect) }
check { puts(cam.read_gray.inspect) }
check { puts(cam.read_rgb.inspect) }

puts "== the range of read_rgb"
ranged = GPU::Camera.open_file(path, 8, 4, fps: 10)
ranged.read_gray
raises { ranged.read_rgb(range: :wide) }
raises { ranged.read_rgb(range: :Limited) }
raises { ranged.read_rgb(range: :"16-235") }
raises { ranged.read_rgb(range: "limited") }
raises { ranged.read_rgb(range: nil) }
raises { ranged.read_rgb(range: true) }
raises { ranged.read_rgb(range: 1) }
raises { ranged.read_rgb(range: 1.5) }
raises { ranged.read_rgb(range: [:limited]) }
raises { ranged.read_rgb(:limited) }
puts "none of them used a frame up, or changed the timestamp:"
check { puts((ranged.timestamp * 1000).round.inspect) }
check { puts(ranged.read_rgb(range: :limited).to_a[0][0].inspect) }
check { puts((ranged.timestamp * 1000).round.inspect) }
puts "at the end of the file:"
raises { ranged.read_rgb(range: :wide) }
raises { ranged.read_rgb(range: "limited") }
check { puts(ranged.read_rgb(range: :limited).inspect) }
puts "the range comes before the camera, closed or missing:"
ranged.close
raises { ranged.read_rgb(range: :wide) }
raises { ranged.read_rgb(range: "limited") }
raises { ranged.read_rgb(range: :limited) }
raises { ranged.dup.read_rgb(range: :wide) }
raises { ranged.dup.read_rgb(range: :limited) }
raises { GPU::Camera.allocate.read_rgb(range: nil) }

puts "== a closed camera"
cam.close
raises { cam.read_gray }
raises { cam.read_rgb }
raises { cam.rewind }
check { puts(cam.close.inspect) }
check { puts([cam.closed?, cam.width, cam.height].inspect) }

puts "== objects without a camera"
cam = GPU::Camera.open_file(path, 8, 4)
raises { cam.dup.width }
raises { cam.dup.read_gray }
raises { cam.dup.read_rgb }
raises { cam.clone.close }
raises { cam.clone.closed? }
raises { GPU::Camera.allocate.timestamp }
raises { GPU::Camera.allocate.rewind }
raises { GPU::Camera.allocate.timestamp_source }
check { puts(cam.read_gray.shape.inspect) }
class Recording < GPU::Camera; end
raises { Recording.open_file(path, 8, 4).dup.height }
begin
  GPU::Camera.new
  puts "new: nothing raised"
rescue NoMethodError
  puts "new: NoMethodError"
end
check { puts(GPU::Camera::Error.superclass.inspect) }

puts "== devices: the arguments, which every system checks alike"
raises { GPU::Camera.open(nil, 8, 4) }
raises { GPU::Camera.open(8, 8, 4) }
raises { GPU::Camera.open("tmp_spinel\0", 8, 4) }
raises { GPU::Camera.open("tmp_spinel_no_device", "8", 4) }
raises { GPU::Camera.open("tmp_spinel_no_device", 7, 4) }
raises { GPU::Camera.open("tmp_spinel_no_device", 8, 0) }
begin
  GPU::Camera.open("tmp_spinel_no_device", 8, 4)
  puts "a device that is not there: nothing raised"
rescue GPU::Camera::Error
  puts "a device that is not there: GPU::Camera::Error"
end

File.delete(path)
File.delete(empty)
File.delete(short)
File.delete(shrinks)
puts "done"
