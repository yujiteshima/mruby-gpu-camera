# Time the two ways of getting a frame's luma into a GPU buffer, without a
# camera. It needs a build that also has this repository's test/capi.
#
#   mruby examples/bench_luma.rb [width] [height] [frames]
#
# "luma" is what GPU::Camera#read_gray does: the Y bytes go from the YUYV
# frame straight into the mapped buffer. "upload" is the first half of the
# other way: the whole YUYV frame is copied into a buffer twice as large. A
# dispatch that takes Y out on the GPU would still have to follow, so the
# other way costs "upload" plus that dispatch. "create" is what both pay for
# making, mapping and releasing a buffer.

width  = (ARGV[0] || 640).to_i
height = (ARGV[1] || 480).to_i
frames = (ARGV[2] || 300).to_i

unless Object.const_defined?(:GPUCameraTest)
  puts "this mruby was built without test/capi"
else
  puts "GPU device: #{GPU.info[:device]} (#{GPU.info[:backend]})"
  puts "#{width}x#{height}, #{frames} frames a run, milliseconds a frame"
  GPUCameraTest.bench(width, height, 20)   # warm up: the device, the allocator
  3.times do |run|
    create, luma, upload = GPUCameraTest.bench(width, height, frames).map { |s| (s / frames * 1000).round(4) }
    puts "run #{run + 1}: create #{create}, luma #{luma}, upload #{upload}"
  end
end
