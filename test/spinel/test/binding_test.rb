# What only the binding for Spinel has: the core's functions in
# GPU::CamNative, and GPU::Camera.wrap and #adopt, with which an object takes
# a camera that the core opened (README.md, "The Spinel form"). Spinel only:
# mruby has no handles, so this program is not a twin.
require "gpu_camera"

def error_of
  yield
  "nothing raised"
rescue StandardError => e
  "#{e.class}: #{e.message}"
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

# The lowest file descriptor that is free (memory_test.rb).
def lowest_free_fd
  n = 0
  n += 1 while File.exist?("/dev/fd/#{n}")
  n
end

# Cameras that nothing holds, made as wrap makes them of the core's handles.
def drop_cameras(path, count)
  i = 0
  while i < count
    GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 0, 0.0, 0.0))
    i += 1
  end
  nil
end

path = "tmp_spinel_binding.yuyv"
File.open(path, "wb") { |f| f.write(yuyv_frame(8, 4, 0) + yuyv_frame(8, 4, 1)) }
missing = "tmp_spinel_missing.yuyv"

puts "== the version of gpu_camera_core.h"
puts GPU::CamNative.gpu_cam_api_version == GPU::CamNative::GPU_CAM_API_VERSION
puts GPU::CamNative.gpu_cam_check_core
puts GPU::CamNative::GPU_CAM_MAX_EXTENT
puts [GPU::CamNative::GPU_CAM_TIME_NONE, GPU::CamNative::GPU_CAM_TIME_DRIVER,
      GPU::CamNative::GPU_CAM_TIME_HOST, GPU::CamNative::GPU_CAM_TIME_FPS].inspect
puts [GPU::CamNative::GPU_CAM_RANGE_FULL, GPU::CamNative::GPU_CAM_RANGE_LIMITED].inspect

puts "== read_rgb after a shutdown of the runtime's core, which takes the pipeline with it"
# This comes before the program's first array, and releases its frame by hand:
# a buffer must not outlive its device and be released on the next one, and
# only the collector knows when an array's buffer goes.
early = GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 0, 0.0, 0.0)
frame = GPU::CamNative.gpu_cam_read_rgb(early)
puts frame.nil?
GPU::Native.gpu_core_buffer_release(frame)
GPU::NANative.gpu_na_shutdown
GPU::Native.gpu_core_shutdown
puts GPU::Native.gpu_core_ready
puts GPU::CamNative.gpu_cam_rewind(early)
puts GPU::NArray.wrap(GPU::UInt8, GPU::CamNative.gpu_cam_read_rgb(early)).to_a[2].inspect
puts GPU::Native.gpu_core_ready
GPU::CamNative.gpu_cam_release(early)

puts "== a camera that the core opened"
handle = GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 1, 10.0, 0.5)
cam = GPU::Camera.wrap(GPU::Camera, handle)
puts cam.class
puts cam.read_gray.to_a[0].inspect
puts (cam.timestamp * 1000).round
puts cam.timestamp_source.inspect
puts [GPU::CamNative.gpu_cam_width(handle), GPU::CamNative.gpu_cam_height(handle)].inspect

puts "== the end of a file is no failure: NULL, and at_end 1"
puts cam.read_gray.to_a[0].inspect
puts GPU::CamNative.gpu_cam_at_end(handle)
puts GPU::CamNative.gpu_cam_read_gray(handle).nil?
puts GPU::CamNative.gpu_cam_at_end(handle)
puts cam.read_gray.inspect

puts "== the same for gpu_cam_read_rgb"
puts GPU::CamNative.gpu_cam_read_rgb(handle).nil?
puts GPU::CamNative.gpu_cam_at_end(handle)
puts cam.read_rgb.inspect

puts "== gpu_cam_read_rgb is gpu_cam_read_rgb_range in full range"
cam.rewind
full = GPU::NArray.wrap(GPU::UInt8, GPU::CamNative.gpu_cam_read_rgb(handle)).to_a
cam.rewind
puts GPU::NArray.wrap(GPU::UInt8, GPU::CamNative.gpu_cam_read_rgb_range(handle, GPU::CamNative::GPU_CAM_RANGE_FULL)).to_a == full
puts GPU::NArray.wrap(GPU::UInt8, GPU::CamNative.gpu_cam_read_rgb_range(handle, GPU::CamNative::GPU_CAM_RANGE_LIMITED)).to_a[2].inspect
puts (cam.timestamp * 1000).round

puts "== a range that the core does not have is refused, and uses no frame up"
cam.rewind
puts GPU::CamNative.gpu_cam_read_rgb_range(handle, 2).nil?
puts error_of { GPU.raise_last }
puts GPU::CamNative.gpu_cam_read_rgb_range(handle, -1).nil?
puts error_of { GPU.raise_last }
puts GPU::CamNative.gpu_cam_at_end(handle)
puts (cam.timestamp * 1000).round
puts cam.read_gray.to_a[0].inspect

puts "== the pipeline of read_rgb: given back by gpu_cam_shutdown, and made again by the next read"
cam.rewind
colors = cam.read_rgb.to_a[2].inspect
puts colors
held = GPU::Native.gpu_core_pipeline_count
cam.read_rgb(range: :limited)
puts "for the other range, #{GPU::Native.gpu_core_pipeline_count - held} more"
GPU::CamNative.gpu_cam_shutdown
puts held - GPU::Native.gpu_core_pipeline_count
GPU::CamNative.gpu_cam_shutdown    # nothing is left to give back
puts held - GPU::Native.gpu_core_pipeline_count
cam.rewind
puts cam.read_rgb.to_a[2].inspect == colors
puts held - GPU::Native.gpu_core_pipeline_count

puts "== a failure of the core, raised by wrap"
puts error_of { GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(missing, 8, 4, 16, 0, 0.0, 0.0)) }
puts error_of { GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(path, 7, 4, 16, 0, 0.0, 0.0)) }
puts error_of { GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(path, 8, 4, 8, 0, 0.0, 0.0)) }
puts error_of { GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 1, 0.0, 0.0)) }
puts error_of { GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 1, 30.0, 1.0e10)) }
puts error_of { GPU::Camera.wrap(GPU::Camera, GPU::CamNative.gpu_cam_open_file(path, 16, 16, 32, 0, 0.0, 0.0)) }

puts "== the checks that the open functions make before they open anything"
puts GPU::CamNative.gpu_cam_check_timeline(30.0, 2.5)
puts error_of { GPU.raise_last if GPU::CamNative.gpu_cam_check_timeline(0.0, 0.0) != 0 }
puts error_of { GPU.raise_last if GPU::CamNative.gpu_cam_check_timeline(30.0, 2.0e9) != 0 }
puts error_of { GPU.raise_last if GPU::CamNative.gpu_cam_check_device("/dev/no-such-camera", 63, 48) != 0 }
puts error_of { GPU.raise_last if GPU::CamNative.gpu_cam_check_device("/dev/no-such-camera", 64, 16385) != 0 }
# A good size passes where devices can be opened (V4L2), and fails elsewhere.
puts (GPU::CamNative.gpu_cam_check_device("/dev/no-such-camera", 64, 48) == 0) == GPU::Camera.v4l2?

puts "== an object takes one camera, and a copy has none"
puts error_of { cam.adopt(handle) }
puts cam.width
puts error_of { cam.dup.width }
puts error_of { cam.clone.read_gray }
puts error_of { GPU::Camera.allocate.width }
other = GPU::Camera.allocate
other.adopt(GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 0, 0.0, 0.0))
puts other.read_gray.to_a[1].inspect

puts "== new is private"
puts error_of { GPU::Camera.new }

puts "== the finalizer of adopt releases the camera"
cam.close
other.close
cam = nil
other = nil
GC.start
fd = lowest_free_fd
drop_cameras(path, 100)
GC.start
puts "every file closed: #{lowest_free_fd == fd}"

File.delete(path)
puts "done"
