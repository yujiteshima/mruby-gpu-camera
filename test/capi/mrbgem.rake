# The gem behind test/camera_test.rb: it reads a frame's bytes, dtype and
# shape through the C API of mruby-gpu-runtime, so the tests do not depend on
# how mruby-gpu-narray reads a GPU::UInt8 back. It also times the two ways of
# getting luma into a buffer (examples/bench_luma.rb).
MRuby::Gem::Specification.new('mruby-gpu-camera-capi-test') do |spec|
  spec.license = 'MIT'
  spec.authors = 'Yuji Teshima'
  spec.summary = 'Test bindings for mruby-gpu-camera'

  spec.add_dependency 'mruby-gpu-camera'
  # As in the camera gem's mrbgem.rake: from GitHub unless the build
  # configuration lists it, and the branch must be named.
  spec.add_dependency 'mruby-gpu-runtime', github: 'yujiteshima/mruby-gpu-runtime', branch: 'main'

  # src/yuyv_luma.h of the camera gem, for the benchmark.
  spec.cc.include_paths << File.expand_path('../../src', File.dirname(File.expand_path(__FILE__)))
end
