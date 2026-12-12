# Check that read_gray returns a fresh frame after the program was busy.
#
#   mruby examples/latency.rb [device] [width] [height]
#
# The program pauses between reads, as it would while it works on a frame.
# After a short pause a frame is already waiting, and read_gray returns at
# once. After a long pause the newest frame is more than three frame periods
# old; read_gray then gives the old frames back and waits for a new one. A
# UVC camera starts filling a buffer only at the start of a frame, so that
# takes the rest of the current frame period plus the time a frame takes to
# arrive: about 25 to 60 ms at 30 frames/s.

device = ARGV[0] || "/dev/video0"
width  = (ARGV[1] || 640).to_i
height = (ARGV[2] || 480).to_i

cam = GPU::Camera.open(device, width, height)
10.times { cam.read_gray }   # let the camera settle

[0.0, 0.05, 0.5, 0.05, 0.5].each do |pause|
  start = Time.now
  nil while Time.now - start < pause   # mruby's default gems have no sleep
  t0 = Time.now
  cam.read_gray
  puts "after a pause of #{pause} s: read_gray took #{((Time.now - t0) * 1000).round(1)} ms"
end
cam.close
