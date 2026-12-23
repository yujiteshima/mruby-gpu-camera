# Frames in color: read_rgb. What it returns, in full and in limited range, is
# compared with the formulas of README.md ("Color"), worked out here in exact
# integers; how it goes along
# with read_gray, with the times and with the end of a file; and that the
# conversion waits in the runtime's batch. mruby runs this program too and
# must print the same bytes (README.md in test/spinel).
require "gpu_camera" if RUBY_ENGINE == "spinel"

# The block prints a value; if it raises instead, the error is printed. Each
# block prints its own value: a helper that inspected the values of all its
# blocks did not compile in Spinel (README.md in test/spinel).
def check
  yield
rescue StandardError => e
  puts "#{e.class}: #{e.message}"
end

# A YUYV frame whose Y, U and V all change from pixel to pixel, from row to
# row and from frame to frame. A row takes `stride` bytes; what is past the
# pixels is 0xEE.
def yuyv_frame(width, height, t, stride)
  out = String.new    # a literal is frozen in Spinel
  y = 0
  while y < height
    row = []
    x = 0
    while x < width
      row << ((x * 7 + y * 13 + t * 29) & 255) << ((90 + x * 9 + y * 11 + t * 5) & 255)
      row << (((x + 1) * 7 + y * 13 + t * 29) & 255) << ((250 - x * 6 - y * 19 - t * 3) & 255)
      x += 2
    end
    row << 0xEE while row.size < stride
    out << row.pack("C*")
    y += 1
  end
  out
end

def write_file(path, bytes)
  File.open(path, "wb") { |f| f.write(bytes) }
end

def clamp8(v)
  return 0 if v < 0
  return 255 if v > 255
  v
end

# BT.601 in full range, in exact integers, as test/camera_test.rb has it.
def rgb_of(y, u, v)
  du = u - 128
  dv = v - 128
  [clamp8((2000 * y + 2804 * dv + 1000).div(2000)),
   clamp8((1174000 * y - 404016 * du - 838396 * dv + 587000).div(1174000)),
   clamp8((2000 * y + 3544 * du + 1000).div(2000))]
end

# BT.601 in limited range, the same way.
def rgb_of_limited(y, u, v)
  dy = y - 16
  du = u - 128
  dv = v - 128
  rb = 219 * 224 * 1000
  g = 219 * 224 * 587000
  [clamp8((2 * 255 * (224 * 1000 * dy + 219 * 1402 * dv) + rb).div(2 * rb)),
   clamp8((2 * 255 * (224 * 587000 * dy - 219 * (202008 * du + 419198 * dv)) + g).div(2 * g)),
   clamp8((2 * 255 * (224 * 1000 * dy + 219 * 1772 * du) + rb).div(2 * rb))]
end

# The rows of pixels that a frame of YUYV in limited range stands for.
def limited_rows(yuyv, width, height, stride)
  rows = []
  y = 0
  while y < height
    row = []
    x = 0
    while x < width
      at = y * stride + x * 2
      u = yuyv.getbyte(at + 1)
      v = yuyv.getbyte(at + 3)
      row << rgb_of_limited(yuyv.getbyte(at), u, v)
      row << rgb_of_limited(yuyv.getbyte(at + 2), u, v)
      x += 2
    end
    rows << row
    y += 1
  end
  rows
end

# And those of a frame in full range.
def rgb_rows(yuyv, width, height, stride)
  rows = []
  y = 0
  while y < height
    row = []
    x = 0
    while x < width
      at = y * stride + x * 2
      u = yuyv.getbyte(at + 1)
      v = yuyv.getbyte(at + 3)
      row << rgb_of(yuyv.getbyte(at), u, v)
      row << rgb_of(yuyv.getbyte(at + 2), u, v)
      x += 2
    end
    rows << row
    y += 1
  end
  rows
end

# A sum of the bytes of rows of pixels, each weighted by its place, so that
# bytes that move change it.
def checksum(rows)
  sum = 0
  k = 0
  rows.each do |row|
    row.each do |pixel|
      pixel.each do |v|
        sum += v.to_i * (k % 13 + 1)
        k += 1
      end
    end
  end
  sum
end

# A time in seconds as a whole number of milliseconds: a Float prints apart in
# the two forms.
def ms(t)
  t.nil? ? nil : (t * 1000).round
end

puts "== colors, two equal pixels of each"
# The 8-bit Y, U and V nearest to each color, a step off a pure one: red needs
# V = 255.5.
names = ["black", "white", "neutral gray", "red", "green", "blue", "yellow", "cyan", "magenta"]
colors = [[0, 128, 128], [255, 128, 128], [128, 128, 128], [76, 85, 255], [150, 44, 21],
          [29, 255, 107], [226, 1, 149], [179, 171, 1], [105, 212, 235]]
bytes = []
colors.each { |c| bytes << c[0] << c[1] << c[0] << c[2] }
swatch_path = "tmp_spinel_colors.yuyv"
write_file(swatch_path, bytes.pack("C*"))
swatches = GPU::Camera.open_file(swatch_path, 18, 1)
row = swatches.read_rgb.to_a[0]
i = 0
while i < names.size
  puts "#{names[i]}: #{row[2 * i].inspect} #{row[2 * i + 1].inspect}"
  i += 1
end
swatches.close

puts "== colors in limited range, where Y is 16 for black and 235 for white"
# The 8-bit Y, U and V nearest to each color. Then a Y below 16 and one above
# 235, alone and with a V that brings red back into 0..255; and the Y, U and V
# whose exact G is nearest to a half, from below and from above.
names = ["black", "white", "neutral gray", "red", "green", "blue", "yellow", "cyan", "magenta",
         "a Y of 0", "with a red V", "a Y of 255", "with a cyan V", "everything at 0", "everything at 255",
         "a G of 168.4999999", "a G of 1.5000001"]
colors = [[16, 128, 128], [235, 128, 128], [126, 128, 128], [81, 90, 240], [145, 54, 34],
          [41, 240, 110], [210, 16, 146], [170, 166, 16], [106, 202, 222],
          [0, 128, 128], [0, 128, 160], [255, 128, 128], [255, 128, 90], [0, 0, 0], [255, 255, 255],
          [144, 14, 159], [34, 242, 97]]
bytes = []
colors.each { |c| bytes << c[0] << c[1] << c[0] << c[2] }
write_file(swatch_path, bytes.pack("C*"))
swatches = GPU::Camera.open_file(swatch_path, 34, 1)
row = swatches.read_rgb(range: :limited).to_a[0]
i = 0
while i < names.size
  puts "#{names[i]}: #{row[2 * i].inspect} #{row[2 * i + 1].inspect}"
  i += 1
end
puts "by the formula: #{[row] == limited_rows(bytes.pack("C*"), 34, 1, 68)}"
swatches.close

puts "== a file of three frames of 8x4"
path = "tmp_spinel_rgb.yuyv"
write_file(path, yuyv_frame(8, 4, 0, 16) + yuyv_frame(8, 4, 1, 16) + yuyv_frame(8, 4, 2, 16))
cam = GPU::Camera.open_file(path, 8, 4, fps: 30, start: 2.5)
i = 0
while i < 3
  frame = cam.read_rgb
  puts "frame #{i}: #{frame.class} #{frame.shape.inspect}, #{ms(cam.timestamp)} ms, #{cam.timestamp_source.inspect}"
  puts "  #{frame.to_a.inspect}"
  puts "  by the formula: #{frame.to_a == rgb_rows(yuyv_frame(8, 4, i, 16), 8, 4, 16)}"
  i += 1
end
puts "the end, where the time of the last frame stays:"
check { puts(cam.read_rgb.inspect) }
check { puts(cam.read_rgb.inspect) }
check { puts(cam.read_gray.inspect) }
check { puts(ms(cam.timestamp).inspect) }
puts "rewind:"
check { puts(cam.rewind.equal?(cam).inspect) }
check { puts(cam.read_rgb.to_a[0][0].inspect) }
check { puts(ms(cam.timestamp).inspect) }

puts "== read_gray and read_rgb in turn: each takes the next frame"
cam.rewind
check { puts(cam.read_gray.to_a[1].inspect) }
check { puts(ms(cam.timestamp).inspect) }
check { puts(cam.read_rgb.to_a[1].inspect) }
check { puts(ms(cam.timestamp).inspect) }
check { puts(cam.read_gray.to_a[1].inspect) }
check { puts(ms(cam.timestamp).inspect) }
check { puts(cam.read_rgb.inspect) }

puts "== the same file in limited range: the frames, the times and the end of the file are as they were"
cam.rewind
i = 0
while i < 3
  frame = cam.read_rgb(range: :limited)
  puts "frame #{i}: #{frame.class} #{frame.shape.inspect}, #{ms(cam.timestamp)} ms, #{cam.timestamp_source.inspect}"
  puts "  #{frame.to_a.inspect}"
  puts "  by the formula: #{frame.to_a == limited_rows(yuyv_frame(8, 4, i, 16), 8, 4, 16)}"
  i += 1
end
check { puts(cam.read_rgb(range: :limited).inspect) }
check { puts(ms(cam.timestamp).inspect) }
puts "the range is that of one read: limited, not given, full"
cam.rewind
check { puts(cam.read_rgb(range: :limited).to_a[1].inspect) }
check { puts(cam.read_rgb.to_a == rgb_rows(yuyv_frame(8, 4, 1, 16), 8, 4, 16)) }
check { puts(cam.read_rgb(range: :full).to_a == rgb_rows(yuyv_frame(8, 4, 2, 16), 8, 4, 16)) }

puts "== frames that end inside a 32-bit word, and padded rows"
sizes = [[2, 1, 4], [6, 5, 12], [6, 5, 16], [6, 5, 13], [18, 5, 48], [50, 3, 100], [514, 3, 1028]]
sizes.each do |size|
  w = size[0]
  h = size[1]
  stride = size[2]
  odd = "tmp_spinel_rgb_size.yuyv"
  yuyv = yuyv_frame(w, h, 0, stride)
  write_file(odd, yuyv)
  one = GPU::Camera.open_file(odd, w, h, stride)
  got = one.read_rgb.to_a
  puts "#{w}x#{h}, a row every #{stride} bytes: checksum #{checksum(got)}, " \
       "by the formula: #{got == rgb_rows(yuyv, w, h, stride)}"
  one.rewind
  got = one.read_rgb(range: :limited).to_a
  puts "  in limited range: checksum #{checksum(got)}, by the formula: #{got == limited_rows(yuyv, w, h, stride)}"
  one.close
  File.delete(odd)
end

puts "== 640x480"
big = "tmp_spinel_rgb_640x480.yuyv"
yuyv = yuyv_frame(640, 480, 0, 1280)
write_file(big, yuyv)
cam640 = GPU::Camera.open_file(big, 640, 480)
frame = cam640.read_rgb
puts "#{frame.shape.inspect}: checksum #{checksum(frame.to_a)}, " \
     "by the formula #{checksum(rgb_rows(yuyv, 640, 480, 1280))}"
cam640.rewind
frame = cam640.read_rgb(range: :limited)
puts "in limited range: checksum #{checksum(frame.to_a)}, " \
     "by the formula #{checksum(limited_rows(yuyv, 640, 480, 1280))}"
cam640.close
File.delete(big)

puts "== the conversion waits in the batch"
GPU.sync
cam.rewind
first = cam.read_rgb
check { puts(GPU.pending.inspect) }
second = cam.read_rgb
check { puts(GPU.pending.inspect) }
red = first[true, true, 0]
puts "the red of the first frame: #{red.shape.inspect} #{red.to_a[2].inspect}"
check { puts(GPU.pending.inspect) }
check { puts(second.to_a[3][7].inspect) }
prof = GPU.profile do
  cam.rewind
  cam.read_rgb
  cam.read_rgb
end
puts "dispatches: #{prof.dispatches.map { |d| d[:label] }.inspect}"
puts "waits: #{prof.waits.map { |w| w[:reason] }.inspect}"
puts "uploads: #{prof.transfers.map { |t| t[:bytes] }.inspect}"
puts "and in both ranges, in one batch:"
GPU.sync
cam.rewind
first = cam.read_rgb(range: :limited)
second = cam.read_rgb
check { puts(GPU.pending.inspect) }
check { puts([first.to_a[3][7], second.to_a[3][7]].inspect) }
prof = GPU.profile do
  cam.rewind
  cam.read_rgb(range: :limited)
  cam.read_rgb
end
puts "dispatches: #{prof.dispatches.map { |d| d[:label] }.inspect}"
cam.rewind
first = cam.read_rgb

puts "== a color frame as Floats"
floats = GPU::SFloat.cast(first)
check { puts([floats.class, floats.shape].inspect) }
check { puts(floats[1, 2, true].to_a.map { |v| v.to_i }.inspect) }

puts "== close"
cam.close
check { puts(cam.read_rgb.inspect) }
check { puts(cam.read_rgb(range: :limited).inspect) }
check { puts(second.to_a[0][1].inspect) }

File.delete(swatch_path)
File.delete(path)
puts "done"
