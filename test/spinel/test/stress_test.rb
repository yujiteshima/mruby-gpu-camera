# What the stress switch shows of a binding that breaks the ownership rule:
# a camera whose object nothing holds while the core reads from its handle
# (gpu_camera_core.h; mruby-gpu-runtime's docs/spinel.md, section 5). With
# GPU_CORE_GC_STRESS=1 the collection inside gpu_cam_read_gray() or
# gpu_cam_read_rgb_range() releases that camera every time, and the core keeps
# it, marked as released, so the read is refused with "the camera was used
# after it was released" instead of reading memory that was freed. Without the
# switch nothing would collect there, and the handle would be freed for good
# when it is collected, so this program turns the switch on for itself before
# the core starts, and prints the same with GPU_CORE_GC_STRESS=1 and without
# it. Spinel only: mruby has no handles.
require "gpu_camera"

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

def error_of
  yield
  "nothing raised"
rescue StandardError => e
  "#{e.class}: #{e.message}"
end

# Opens a camera as a binding does, and lets go of its object at once: the
# object lives only in this method's frame, which is gone when it returns.
def unheld_camera(path)
  handle = GPU::CamNative.gpu_cam_open_file(path, 8, 4, 16, 0, 0.0, 0.0)
  GPU::Camera.wrap(GPU::Camera, handle)
  handle
end

# The core reads the switch once, when it starts (gpu_init), which nothing
# above has made it do.
ENV["GPU_CORE_GC_STRESS"] = "1"
GPU.memory    # starts the core
puts "== the switch is on"
if GPU::Native.gpu_core_memory(GPU::Native::GPU_CORE_MEMORY_GC_STRESS) != 1
  puts "no: the core started before this program set GPU_CORE_GC_STRESS"
  exit 1
end
puts "yes"

path = "tmp_spinel_stress.yuyv"
File.open(path, "wb") { |f| f.write(yuyv_frame(8, 4, 0) + yuyv_frame(8, 4, 1)) }

puts "== a camera that is held reads as always"
cam = GPU::Camera.open_file(path, 8, 4)
puts cam.read_gray.to_a[0].inspect

puts "== a camera that nothing holds is refused"
handle = unheld_camera(path)
puts GPU::CamNative.gpu_cam_read_gray(handle).nil?
puts GPU::CamNative.gpu_cam_at_end(handle)
puts error_of { GPU.raise_last }
puts GPU::CamNative.gpu_cam_check_open(handle)
puts error_of { GPU.raise_last }
puts GPU::CamNative.gpu_cam_closed(handle)
puts error_of { GPU.raise_last if GPU::CamNative.gpu_cam_rewind(handle) != 0 }
GPU::CamNative.gpu_cam_close(handle)
puts GPU::CamNative.gpu_cam_check_open(handle)
puts error_of { GPU.raise_last }
GPU::CamNative.gpu_cam_release(handle)    # a second release, which is ignored
puts "released twice: ignored"

puts "== nor does read_rgb read from one: the first of its two buffers collects it"
handle = unheld_camera(path)
puts GPU::CamNative.gpu_cam_read_rgb(handle).nil?
puts GPU::CamNative.gpu_cam_at_end(handle)
puts error_of { GPU.raise_last }
puts GPU::CamNative.gpu_cam_read_rgb(handle).nil?
puts error_of { GPU.raise_last }
handle = unheld_camera(path)
puts GPU::CamNative.gpu_cam_read_rgb_range(handle, GPU::CamNative::GPU_CAM_RANGE_LIMITED).nil?
puts GPU::CamNative.gpu_cam_at_end(handle)
puts error_of { GPU.raise_last }

puts "== the camera that is held reads on"
puts cam.read_rgb.to_a[0].inspect
puts cam.read_gray.inspect
puts cam.read_rgb.inspect
cam.rewind
puts cam.read_gray.to_a[1].inspect
puts cam.read_rgb.to_a[1].inspect
cam.rewind
puts cam.read_rgb(range: :limited).to_a[1].inspect
puts cam.read_rgb(range: :limited).to_a[1].inspect
cam.close

File.delete(path)
puts "done"
