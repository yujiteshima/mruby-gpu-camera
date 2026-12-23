# Cameras and frames that nothing holds give back what they hold: a camera its
# file, when its object is collected; a frame its buffer, when the runtime's
# core collects because the buffers have grown by GPU.gc_threshold; and
# read_rgb the buffer it uploads with. Every frame is checked while the
# collections run. mruby runs this program too and must print the same bytes,
# so it prints what both forms must agree on, not the counts that their
# collectors decide (README.md in test/spinel).
require "gpu_camera" if RUBY_ENGINE == "spinel"

def check
  yield
rescue StandardError => e
  puts "#{e.class}: #{e.message}"
end

# A YUYV frame whose luma at (x, y) is (x * 7 + y * 13 + t * 29) & 255.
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

# The lowest file descriptor that is free: the one that the next file a camera
# opens takes. /dev/fd/n exists while n is open, on macOS and on Linux.
def lowest_free_fd
  n = 0
  n += 1 while File.exist?("/dev/fd/#{n}")
  n
end

# A camera that nothing holds once this returns.
def open_and_drop(path)
  GPU::Camera.open_file(path, 8, 4).width
end

path = "tmp_spinel_memory.yuyv"
write_file(path, yuyv_frame(8, 4, 0) + yuyv_frame(8, 4, 1) + yuyv_frame(8, 4, 2) + yuyv_frame(8, 4, 3))
bad = "tmp_spinel_memory_bad.yuyv"
write_file(bad, yuyv_frame(8, 4, 0)[0, 40])

GPU.pool_limit = 0      # a freed buffer goes back to the device at once

# A frame read, cast and cropped once before the file descriptors are
# counted: the device and its driver open files of their own the first time
# they are used, and the crop at the end needs nothing new then.
warm = GPU::Camera.open_file(path, 8, 4)
GPU::SFloat.cast(warm.read_gray)[2...3, 0...4].to_a
warm.close
warm = nil
GC.start

puts "== the file of a camera"
fd = lowest_free_fd
cam = GPU::Camera.open_file(path, 8, 4)
puts "open: #{File.exist?("/dev/fd/#{fd}")}"
cam.close
puts "after close: #{File.exist?("/dev/fd/#{fd}")}"
cam = nil
open_and_drop(path)    # whether its file is open now is the collector's choice
GC.start
puts "a camera that nothing holds, after GC.start: #{File.exist?("/dev/fd/#{fd}")}"

puts "== 600 cameras that nothing holds, a collection every 50"
errors = 0
n = 0
while n < 600
  begin
    c = GPU::Camera.open_file(path, 8, 4)
    errors += 1 if c.read_gray.to_a[1][2] != 27
  rescue StandardError
    errors += 1
  end
  c = nil
  GC.start if n % 50 == 49
  n += 1
end
GC.start
puts "errors: #{errors}"
puts "every file closed: #{lowest_free_fd == fd}"

puts "== 3000 opens that fail"
failed = 0
n = 0
while n < 3000
  begin
    GPU::Camera.open_file(bad, 8, 4)
  rescue GPU::Camera::Error
    failed += 1
  end
  n += 1
end
puts "failed: #{failed}"
puts "every file closed: #{lowest_free_fd == fd}"

puts "== 2000 frames from one camera, a collection every 64 frames"
cam = GPU::Camera.open_file(path, 8, 4)
before = GPU.memory[:bytes]
frame = cam.read_gray
one = GPU.memory[:bytes] - before
frame = nil
GPU.gc_threshold = 64 * one
GC.start
start = GPU.memory[:buffers]
cam.rewind
wrong = 0
most = 0
t = 0
n = 0
while n < 2000
  frame = cam.read_gray
  if frame.nil?
    cam.rewind
    t = 0
    frame = cam.read_gray
  end
  wrong += 1 if frame.to_a[1][2] != ((2 * 7 + 1 * 13 + t * 29) & 255)
  alive = GPU.memory[:buffers]
  most = alive if alive > most
  t += 1
  n += 1
end
puts "wrong frames: #{wrong}"
puts "most frames alive, beyond those before: under 100: #{most - start < 100}"

puts "== 500 color frames from it, each made with a second buffer that is given back"
cam.rewind
wrong = 0
most = 0
t = 0
n = 0
while n < 500
  frame = cam.read_rgb
  if frame.nil?
    cam.rewind
    t = 0
    frame = cam.read_rgb
  end
  # U is 200, so the blue of every pixel is Y + 1.772 * 72, which is Y + 127.6.
  wrong += 1 if frame.to_a[1][2][2] != 2 * 7 + 1 * 13 + t * 29 + 128
  alive = GPU.memory[:buffers]
  most = alive if alive > most
  t += 1
  n += 1
end
puts "wrong frames: #{wrong}"
puts "most buffers alive, beyond those before: under 100: #{most - start < 100}"

puts "== a frame outlives its camera"
cam = GPU::Camera.open_file(path, 8, 4)
cam.read_gray
frame = cam.read_gray
cam = nil
open_and_drop(path)
GC.start
check { puts(frame.to_a[1].inspect) }
check { puts(GPU::SFloat.cast(frame)[2...3, 0...4].to_a.map { |row| row.map { |v| v.to_i } }.inspect) }

puts "== what is left"
frame = nil
GC.start
puts "frames alive, beyond those before: under 8: #{GPU.memory[:buffers] - start < 8}"
puts "every file closed: #{lowest_free_fd == fd}"

File.delete(path)
File.delete(bad)
puts "done"
