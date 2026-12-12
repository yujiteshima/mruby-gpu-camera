# Check that read_gray returns a fresh frame after the program was busy.
#
#   mruby examples/latency.rb [device] [width] [height]
#
# The program pauses between reads, as it would while it works on a frame.
# After a short pause a frame is already waiting, and read_gray returns at
# once. After a pause longer than four frame periods, all of the driver's
# buffers are full of old frames; read_gray then drops them and waits for the
# next frame, so it takes up to one frame period (33 ms at 30 frames/s).

device = ARGV[0] || "/dev/video0"
width  = (ARGV[1] || 640).to_i
height = (ARGV[2] || 480).to_i

# TODO(narray#12, narray#13): until mruby-gpu-narray has GPU::UInt8, an empty
# subclass stands in for it, as in test/camera_test.rb.
unless GPU.const_defined?(:UInt8)
  class GPU::UInt8 < GPU::NArray; end
end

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
