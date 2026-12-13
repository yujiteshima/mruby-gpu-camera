# Recorded frames, read as Example 1 reads them: a file opened, its frames read
# to the end, rewound and read again, with the times of the frames; and what a
# camera tells about itself. mruby runs this program too and must print the
# same bytes (README.md in test/spinel).
require "gpu_camera" if RUBY_ENGINE == "spinel"

# The block prints a value; if it raises instead, the error is printed. Each
# block prints its own value: a helper that inspected the values of all its
# blocks did not compile in Spinel (README.md in test/spinel).
def check
  yield
rescue StandardError => e
  puts "#{e.class}: #{e.message}"
end

# A YUYV frame whose luma at (x, y) is (x * 7 + y * 13 + t * 29) & 255. Its
# chroma bytes are not grey, so a chroma byte taken for luma would show. A row
# takes `stride` bytes; what is past the pixels is 0xEE.
def yuyv_frame(width, height, t, stride)
  out = String.new    # a literal is frozen in Spinel
  y = 0
  while y < height
    row = []
    x = 0
    while x < width
      row << ((x * 7 + y * 13 + t * 29) & 255) << 200
      row << (((x + 1) * 7 + y * 13 + t * 29) & 255) << 60
      x += 2
    end
    row << 0xEE while row.size < stride
    out << row.pack("C*")
    y += 1
  end
  out
end

def write_frames(path, width, height, count, stride)
  File.open(path, "wb") do |f|
    t = 0
    while t < count
      f.write(yuyv_frame(width, height, t, stride))
      t += 1
    end
  end
end

# The sum of a frame's luma, from its elements on the host.
def luma_sum(frame)
  sum = 0
  frame.to_a.each { |row| row.each { |v| sum += v } }
  sum
end

# A sum of the values of rows of numbers, each weighted by its place, so that
# values that move change it. A Float is taken as the Integer it holds.
def checksum(rows)
  sum = 0
  k = 0
  rows.each do |row|
    row.each do |v|
      sum += v.to_i * (k % 13 + 1)
      k += 1
    end
  end
  sum
end

# A time in seconds as a whole number of milliseconds: a Float prints apart in
# the two forms.
def ms(t)
  t.nil? ? nil : (t * 1000).round
end

puts "== the system: what holds on every system"
check { puts([true, false].include?(GPU::Camera.v4l2?).inspect) }
t0 = GPU::Camera.now
t1 = GPU::Camera.now
check { puts([t0.class, t0 > 0, t1 >= t0].inspect) }

path = "tmp_spinel_frames.yuyv"
write_frames(path, 8, 4, 3, 16)

puts "== a file of three frames of 8x4"
cam = GPU::Camera.open_file(path, 8, 4)
puts cam.class
check { puts([cam.width, cam.height].inspect) }
check { puts(cam.closed?.inspect) }
check { puts(cam.timestamp.inspect) }
check { puts(cam.timestamp_source.inspect) }
i = 0
while i < 3
  frame = cam.read_gray
  puts "frame #{i}: #{frame.class} #{frame.shape.inspect}"
  puts "  #{frame.to_a.inspect}"
  i += 1
end
puts "the end:"
check { puts(cam.read_gray.inspect) }
check { puts(cam.read_gray.inspect) }
puts "rewind:"
check { puts(cam.rewind.equal?(cam).inspect) }
check { puts(cam.read_gray.to_a[0].inspect) }

puts "== ten frames, as Example 1 reads them: at the end, rewind"
cam.rewind
sums = []
n = 0
while n < 10
  frame = cam.read_gray
  if frame.nil?
    cam.rewind
    frame = cam.read_gray
  end
  sums << luma_sum(frame)
  n += 1
end
check { puts(sums.inspect) }

puts "== a frame on the GPU, as Example 1 uses it"
frame = cam.read_gray
part = GPU::SFloat.cast(frame)[1...3, 2...6]
puts part.class
check { puts(part.shape.inspect) }
check { puts(part.to_a.map { |row| row.map { |v| v.to_i } }.inspect) }
check { puts((frame + frame).to_a[3].inspect) }

puts "== times: fps: 30, start: 2.5"
timed = GPU::Camera.open_file(path, 8, 4, fps: 30, start: 2.5)
check { puts(ms(timed.timestamp).inspect) }
check { puts(timed.timestamp_source.inspect) }
i = 0
while i < 3
  timed.read_gray
  puts "frame #{i}: #{ms(timed.timestamp)} ms, #{timed.timestamp_source.inspect}"
  i += 1
end
puts "the end, then rewind: the time of the last frame stays"
check { puts(timed.read_gray.inspect) }
check { puts(ms(timed.timestamp).inspect) }
timed.rewind
check { puts(ms(timed.timestamp).inspect) }
timed.read_gray
check { puts(ms(timed.timestamp).inspect) }

puts "== fps: 25 alone"
rate = GPU::Camera.open_file(path, 8, 4, fps: 25)
rate.read_gray
rate.read_gray
check { puts(ms(rate.timestamp).inspect) }
check { puts(rate.timestamp_source.inspect) }

puts "== padded rows: 6x2, a row every 16 bytes"
padded = "tmp_spinel_padded.yuyv"
write_frames(padded, 6, 2, 1, 16)
check { puts(GPU::Camera.open_file(padded, 6, 2, 16).read_gray.to_a.inspect) }

puts "== Example 1's frames: 640x480, cast and cropped as Example 1 crops them"
big = "tmp_spinel_640x480.yuyv"
write_frames(big, 640, 480, 2, 1280)
cam640 = GPU::Camera.open_file(big, 640, 480)
i = 0
while i < 2
  frame = cam640.read_gray
  img = GPU::SFloat.cast(frame)[112...368, 192...448]
  puts "frame #{i}: #{frame.shape.inspect}, checksum #{checksum(frame.to_a)}; " \
       "crop #{img.shape.inspect}, checksum #{checksum(img.to_a)}"
  i += 1
end
check { puts(cam640.read_gray.inspect) }
cam640.close
File.delete(big)

puts "== close"
check { puts(cam.close.inspect) }
check { puts(cam.closed?.inspect) }
check { puts([cam.width, cam.height].inspect) }
check { puts(cam.read_gray.inspect) }
check { puts(cam.close.inspect) }
timed.close
check { puts(ms(timed.timestamp).inspect) }
check { puts(timed.timestamp_source.inspect) }

puts "== a class of one's own"
# open and open_file make the object without new, in both forms, so the
# subclass's initialize does not run (README.md, "The Spinel form").
class Recording < GPU::Camera
  def initialize
    @note = "initialize ran"
  end

  def note
    @note.nil? ? "initialize did not run" : @note
  end

  def luma_at(y, x)
    read_gray.to_a[y][x]
  end
end
rec = Recording.open_file(path, 8, 4)
puts rec.class
check { puts(rec.is_a?(GPU::Camera).inspect) }
puts rec.note
check { puts(rec.luma_at(1, 2).inspect) }
check { puts(rec.read_gray.class.inspect) }
rec.close

File.delete(path)
File.delete(padded)
puts "done"
