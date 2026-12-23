MRuby::Gem::Specification.new('mruby-gpu-camera') do |spec|
  spec.license = 'MIT'
  spec.authors = 'Yuji Teshima'
  spec.version = '0.2.0'
  spec.summary = 'Camera frames as GPU arrays for mruby: V4L2 capture, luma or RGB of YUYV as GPU::UInt8'

  # A frame is a buffer of mruby-gpu-runtime (gpu_runtime.h), wrapped as a
  # GPU::UInt8 of mruby-gpu-narray. Neither gem is on mgem-list yet, so they
  # come from GitHub unless the build configuration already lists them (for
  # example from a local path). Name the branch: mruby clones "master" when
  # none is given, and these repositories have only "main".
  spec.add_dependency 'mruby-gpu-runtime', github: 'yujiteshima/mruby-gpu-runtime', branch: 'main'
  spec.add_dependency 'mruby-gpu-narray',  github: 'yujiteshima/mruby-gpu-narray',  branch: 'main'

  # The core: plain C in src/core/ (gpu_camera_core.h), with no mruby header
  # (mruby-gpu-runtime's docs/spinel.md), on the runtime's core. The binding
  # for mruby is src/camera.c. mruby compiles only src/*.c by itself, so the
  # core's files are added here. src/core/ also holds a copy of the runtime's
  # gpu_core.h, which the core includes from beside it, and which
  # .github/workflows/header-copies.yml compares with the runtime's. The
  # shader of read_rgb is committed as SPIR-V, in src/core/shader/, so the
  # build runs no shader compiler (shader/Makefile).
  #
  # src/core/ is exported as well. test/capi builds the capture code, the
  # clock and src/camera.c a second time over a simulated driver, and finds
  # src/core/v4l2_capture.c, frame_time.c, yuyv_luma.h and yuyv_rgb.h through
  # it.
  spec.cc.include_paths << File.join(dir, 'src/core')
  spec.objs += Dir.glob(File.join(dir, 'src/core/*.c')).map do |f|
    objfile(f.relative_path_from(dir).pathmap("#{build_dir}/%X"))
  end
  spec.export_include_paths << File.join(dir, 'src/core')

  # The tests are what mruby reads by default, test/**/*.rb, but for
  # test/spinel/: the programs that `spin test` runs on the binding for
  # Spinel (test/spinel/README.md), and spin's caches beside them.
  spec.test_rbfiles = Dir.glob(File.join(dir, 'test/**/*.rb')).reject do |f|
    f.start_with?(File.join(dir, 'test/spinel/'))
  end.sort

  # No library of its own: V4L2 is part of the Linux kernel's headers, and the
  # Vulkan loader comes with mruby-gpu-runtime. On another system the V4L2
  # code is left out (src/core/v4l2_capture.c), and only recorded frames can
  # be read.
end
