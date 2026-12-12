MRuby::Gem::Specification.new('mruby-gpu-camera') do |spec|
  spec.license = 'MIT'
  spec.authors = 'Yuji Teshima'
  spec.version = '0.1.0'
  spec.summary = 'Camera frames as GPU arrays for mruby: V4L2 capture, luma of YUYV as GPU::UInt8'

  # A frame is a buffer of mruby-gpu-runtime (gpu_runtime.h), wrapped as a
  # GPU::UInt8 of mruby-gpu-narray. Neither gem is on mgem-list yet, so they
  # come from GitHub unless the build configuration already lists them (for
  # example from a local path). Name the branch: mruby clones "master" when
  # none is given, and these repositories have only "main".
  spec.add_dependency 'mruby-gpu-runtime', github: 'yujiteshima/mruby-gpu-runtime', branch: 'main'
  spec.add_dependency 'mruby-gpu-narray',  github: 'yujiteshima/mruby-gpu-narray',  branch: 'main'

  # No library of its own: V4L2 is part of the Linux kernel's headers, and the
  # Vulkan loader comes with mruby-gpu-runtime. On another system the V4L2
  # code is left out (src/v4l2_capture.c), and only recorded frames can be
  # read.
end
