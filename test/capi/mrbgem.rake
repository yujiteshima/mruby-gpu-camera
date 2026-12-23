# The gem behind test/camera_test.rb. It has what the tests cannot get from
# Ruby:
#
# - a frame's bytes, dtype and shape, read through the C API of
#   mruby-gpu-runtime, below mruby-gpu-narray
# - a simulated V4L2 driver, and GPUCameraTest::SimCamera, the camera gem's
#   own capture code and class built over it, so that reading from a device
#   is tested without a camera, on every system
# - the timing of the two ways of getting luma into a buffer
#   (examples/bench_luma.rb)
MRuby::Gem::Specification.new('mruby-gpu-camera-capi-test') do |spec|
  spec.license = 'MIT'
  spec.authors = 'Yuji Teshima'
  spec.summary = 'Test bindings for mruby-gpu-camera'

  spec.add_dependency 'mruby-gpu-camera'
  # As in the camera gem's mrbgem.rake: from GitHub unless the build
  # configuration lists it, and the branch must be named.
  spec.add_dependency 'mruby-gpu-runtime', github: 'yujiteshima/mruby-gpu-runtime', branch: 'main'

  # The camera gem's src, for its camera.c, which this gem builds a second
  # time over a simulated driver and its clock (src/sim_camera.c), with the
  # core that camera.c takes in then. The rest comes from the camera gem's
  # core, src/core/, which that gem exports: yuyv_luma.h for the benchmark,
  # and v4l2_capture.c and frame_time.c, built a second time too
  # (src/sim_capture.c, src/sim_frame_time.c). Those sources include
  # sim_videodev2.h, which is in this gem's own src. The conversion to RGB
  # (yuyv_rgb.c) is not built again: the camera gem's is called.
  here = File.dirname(File.expand_path(__FILE__))
  spec.cc.include_paths << File.expand_path('../../src', here)
  spec.cc.include_paths << File.join(here, 'src')
end
