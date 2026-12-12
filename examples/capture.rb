# Read frames from a camera, or from a file of raw YUYV, and report on them.
#
#   mruby examples/capture.rb [source] [width] [height] [frames]
#
#   source   a V4L2 device (the default is /dev/video0), or a file of raw
#            YUYV frames; anything that does not start with /dev/ is a file
#   width    the default is 640
#   height   the default is 480
#   frames   how many to read; the default is 30
#
# It prints the size the source really gives, the time of each read, and the
# frame rate. Then it looks at the last frame: its class and shape, its
# darkest, brightest and mean luma, and the first steps of a filter (a square
# cut from the centre, as floats). It saves the frame as capture.pgm in the
# current directory, to look at.

source = ARGV[0] || "/dev/video0"
width  = (ARGV[1] || 640).to_i
height = (ARGV[2] || 480).to_i
count  = (ARGV[3] || 30).to_i

puts "GPU device: #{GPU.info[:device]} (#{GPU.info[:backend]})"
is_file = source[0, 5] != "/dev/"
cam = is_file ? GPU::Camera.open_file(source, width, height) : GPU::Camera.open(source, width, height)
puts "source: #{source}, #{cam.width}x#{cam.height}" +
     (cam.width == width && cam.height == height ? "" : " (asked for #{width}x#{height})")

frame = nil
times = []
count.times do
  t0 = Time.now
  got = cam.read_gray
  break if got.nil?   # the end of a file
  times << Time.now - t0
  frame = got
end
cam.close

if frame.nil?
  puts "no frame was read"
else
  # The first reads include the camera's start and the start of the GPU device.
  steady = times.size > 5 ? times[5, times.size] : times
  total = 0.0
  steady.each { |t| total += t }
  puts "frames read: #{times.size}"
  puts "first read: #{(times[0] * 1000).round(1)} ms"
  puts "later reads: #{(total / steady.size * 1000).round(2)} ms each, #{(steady.size / total).round(1)} frames/s"

  # The frame is a GPU::UInt8 of mruby-gpu-narray. Its mean is computed on the
  # GPU; to_a copies it to the host, row by row.
  puts "frame: #{frame.class}, shape #{frame.shape.inspect}"
  rows = frame.to_a
  lo = 255
  hi = 0
  rows.each do |row|
    row.each do |v|
      lo = v if v < lo
      hi = v if v > hi
    end
  end
  puts "luma: min #{lo}, max #{hi}, mean #{frame.mean.round(1)}"

  # What a filter starts with: the largest power-of-two square that fits, up
  # to 256x256, cut from the centre on the GPU and cast to floats in 0..1.
  side = 256
  side /= 2 while side > cam.width || side > cam.height
  top  = (cam.height - side) / 2
  left = (cam.width - side) / 2
  square = GPU::SFloat.cast(frame[top...(top + side), left...(left + side)]) / 255
  puts "centre: #{square.class}, shape #{square.shape.inspect}, mean #{square.mean.round(3)}"

  File.open("capture.pgm", "wb") do |file|
    file.write("P5\n#{cam.width} #{cam.height}\n255\n")
    rows.each { |row| file.write(row.pack("C*")) }
  end
  puts "saved the last frame as capture.pgm"
end
