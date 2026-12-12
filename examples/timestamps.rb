# Print the timestamp of each frame, from a camera or from a file of raw YUYV.
#
#   mruby examples/timestamps.rb [source] [width] [height] [frames] [fps]
#
#   source   a V4L2 device (the default is /dev/video0), or a file of raw
#            YUYV frames; anything that does not start with /dev/ is a file
#   width    the default is 640
#   height   the default is 480
#   frames   how many to read; the default is 10
#   fps      for a file: the frame rate it was recorded at; the default is 30
#
# For each frame it prints the timestamp, in seconds on CLOCK_MONOTONIC, and
# the step from the frame before. For a camera it also prints the frame's age
# when read_gray returned: GPU::Camera.now reads the same clock. With a UVC
# camera at 30 frames/s, expect steps of 33.3 ms (or a multiple, when frames
# were skipped) and ages of 25 to 60 ms, the first frame's too: the timestamp
# is the time the frame started to arrive (with uvcvideo's default settings),
# and the frame is returned when all of it has.
#
# A file has no times of its own: frame n is at n / fps.

source = ARGV[0] || "/dev/video0"
width  = (ARGV[1] || 640).to_i
height = (ARGV[2] || 480).to_i
count  = (ARGV[3] || 10).to_i
fps    = (ARGV[4] || 30).to_f

is_file = source[0, 5] != "/dev/"
cam = is_file ? GPU::Camera.open_file(source, width, height, fps: fps) : GPU::Camera.open(source, width, height)
puts "source: #{source}, #{cam.width}x#{cam.height}"

previous = nil
count.times do |n|
  break if cam.read_gray.nil?   # the end of a file
  now = GPU::Camera.now
  t = cam.timestamp
  line = "frame #{n}: timestamp #{t.round(6)} s"
  line += ", #{((t - previous) * 1000).round(2)} ms after the last" if previous
  line += ", #{((now - t) * 1000).round(2)} ms old when read_gray returned" unless is_file
  puts line
  previous = t
end
puts "the timestamps come from: #{cam.timestamp_source.inspect}"
puts "  (:driver is the V4L2 buffer's timestamp; :host is the clock read when the frame was taken from the driver, because the driver's timestamp is not a time on CLOCK_MONOTONIC; :fps is n / fps)"
cam.close
