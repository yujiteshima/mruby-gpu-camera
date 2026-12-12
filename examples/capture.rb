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
# frame rate. In a build that also has this repository's test/capi, it checks
# the last frame's dtype and shape, prints its darkest, brightest and mean
# luma, and saves it as capture.pgm in the current directory, to look at.

source = ARGV[0] || "/dev/video0"
width  = (ARGV[1] || 640).to_i
height = (ARGV[2] || 480).to_i
count  = (ARGV[3] || 30).to_i

# TODO(narray#12, narray#13): until mruby-gpu-narray has GPU::UInt8, an empty
# subclass stands in for it, as in test/camera_test.rb.
unless GPU.const_defined?(:UInt8)
  puts "NOTE GPU::UInt8 is not in this mruby-gpu-narray yet; using an empty stand-in"
  class GPU::UInt8 < GPU::NArray; end
end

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
  puts "frame class: #{frame.class}"

  if Object.const_defined?(:GPUCameraTest)
    bytes = GPUCameraTest.bytes(frame)
    lo = 255
    hi = 0
    sum = 0
    bytes.each_byte do |b|
      lo = b if b < lo
      hi = b if b > hi
      sum += b
    end
    puts "dtype: #{GPUCameraTest.dtype(frame)}, shape: #{GPUCameraTest.shape(frame).inspect}"
    puts "luma: min #{lo}, max #{hi}, mean #{(sum.to_f / bytes.size).round(1)}"
    File.open("capture.pgm", "wb") do |file|
      file.write("P5\n#{cam.width} #{cam.height}\n255\n")
      file.write(bytes)
    end
    puts "saved the last frame as capture.pgm"
  else
    puts "(build with test/capi as well to check the frame and save it as capture.pgm)"
  end
end
