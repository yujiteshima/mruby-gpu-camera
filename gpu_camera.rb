# gpu_camera.rb -- the binding for Spinel of mruby-gpu-camera (mruby-gpu-runtime's
# docs/spinel.md, sections 6 and 8).
#
# This file is to Spinel what src/camera.c is to mruby. It declares the core's
# functions (src/core/gpu_camera_core.h) with ffi_func, and defines GPU::Camera
# over them with the methods, the checks and the messages of the binding for
# mruby. spin compiles the core (spin.toml), and never the binding for mruby.
#
#   require "gpu_camera"
#
# A frame is a GPU::UInt8 of mruby-gpu-narray: GPU::NArray.wrap makes it of the
# buffer that the core returns. What the Spinel form has, and where it differs
# from the mruby form, is in README.md, "The Spinel form". The programs in
# test/spinel/ run this file, and mruby runs most of them too.
#
# The rules that the bindings for Spinel follow (mruby-gpu-runtime's
# docs/spinel.md, sections 5 and 8):
#
# - A handle is a :ptr. It lives in an instance variable or a local, never in
#   an Array or a Hash of mixed values.
# - A camera whose handle is passed to a core function is held in a local, in
#   self or in an argument until the call returns: gpu_cam_read_gray() and
#   gpu_cam_read_rgb_range() make buffers, so the runtime's core may run the
#   collect hook inside them, and the camera's finalizer must not free the
#   camera then.
# - A class defines initialize, never self.new. GPU::Camera defines neither: a
#   camera is made by open or open_file.
# - An ffi_func is called through its module, spelled out:
#   GPU::CamNative.gpu_cam_open. Spinel does not follow a constant that names a
#   module to the module's functions.
require "gpu_runtime"
require "gpu_narray"

module GPU
  # The core's functions and constants (src/core/gpu_camera_core.h). The C
  # types are those of the header; a handle is a gpu_camera *, and a frame is a
  # gpu_core_buffer *.
  module CamNative
    # The version of gpu_camera_core.h that this file was written against.
    ffi_const :GPU_CAM_API_VERSION, 3    # (0 << 16) | 3
    ffi_func :gpu_cam_api_version, [], :long
    ffi_func :gpu_cam_check_core,  [], :long
    ffi_func :gpu_cam_shutdown,    [], :void

    # The system
    ffi_func :gpu_cam_has_v4l2, [], :long
    ffi_func :gpu_cam_now,      [], :double

    # Opening
    ffi_const :GPU_CAM_MAX_EXTENT, 16384
    ffi_func :gpu_cam_check_size,  [:int64, :int64], :long
    ffi_func :gpu_cam_check_frame, [:int64, :int64, :int64], :long
    ffi_func :gpu_cam_check_times, [:long, :long], :long
    ffi_func :gpu_cam_check_timeline, [:double, :double], :long
    ffi_func :gpu_cam_check_device, [:str, :int64, :int64], :long
    ffi_func :gpu_cam_open,        [:str, :int64, :int64], :ptr
    ffi_func :gpu_cam_open_file,   [:str, :int64, :int64, :int64, :long, :double, :double], :ptr

    # Reading
    ffi_func :gpu_cam_check_open, [:ptr], :long
    ffi_func :gpu_cam_read_gray,  [:ptr], :ptr
    ffi_const :GPU_CAM_RANGE_FULL,    0
    ffi_const :GPU_CAM_RANGE_LIMITED, 1
    ffi_func :gpu_cam_read_rgb_range, [:ptr, :long], :ptr
    ffi_func :gpu_cam_read_rgb,   [:ptr], :ptr
    ffi_func :gpu_cam_at_end,     [:ptr], :long
    ffi_func :gpu_cam_rewind,     [:ptr], :long

    # What a camera knows, open or closed
    ffi_func :gpu_cam_width,  [:ptr], :int64
    ffi_func :gpu_cam_height, [:ptr], :int64
    ffi_const :GPU_CAM_TIME_NONE,   0
    ffi_const :GPU_CAM_TIME_DRIVER, 1
    ffi_const :GPU_CAM_TIME_HOST,   2
    ffi_const :GPU_CAM_TIME_FPS,    3
    ffi_func :gpu_cam_timestamp_source, [:ptr], :long
    ffi_func :gpu_cam_timestamp,        [:ptr], :double

    # Closing
    ffi_func :gpu_cam_close,   [:ptr], :void
    ffi_func :gpu_cam_closed,  [:ptr], :long
    ffi_func :gpu_cam_release, [:ptr], :void
  end

  # The core checks that the runtime's core is the version of its copy of
  # gpu_core.h (src/core/), as mrb_mruby_gpu_camera_gem_init does in mruby.
  GPU.raise_last if GPU::CamNative.gpu_cam_check_core != 0

  # Frames from a V4L2 device or from a file of raw YUYV frames, as GPU::UInt8
  # arrays of their luma or of their colors (src/camera.c has the same methods
  # for mruby).
  class Camera
    # A device or a file that cannot be opened or read: the core's
    # GPU_CORE_CAMERA, which GPU.raise_last raises as this class.
    class Error < StandardError; end

    # A camera is made by open or open_file. mruby undefines new; here it is
    # private, so new raises NoMethodError too, with Spinel's message.
    private_class_method :new

    # GPU::Camera.open(device, width, height): a V4L2 device, which gives YUYV
    # frames of width x height, or of the size it chooses (#width, #height).
    def self.open(device, width, height)
      dev = Camera.string_arg(device).to_s    # .to_s: see string_arg
      w = Camera.integer_arg(width)
      h = Camera.integer_arg(height)
      Camera.wrap(self, GPU::CamNative.gpu_cam_open(dev, w, h))
    end

    # GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: nil):
    # a file of raw YUYV frames, frame after frame with no header. A row starts
    # every `stride` bytes. With fps, frame n has the timestamp start + n / fps.
    #
    # The arguments are read as mruby's mrb_get_args reads them ("zii|i?:"),
    # with its messages, and checked in the same order: the size, the stride,
    # start: without fps:, the conversion of fps: and start:, then the core
    # (their ranges, the file). The stride comes through a splat, so that a nil
    # given for it is refused, as mruby refuses it.
    def self.open_file(path, width, height, *stride, fps: nil, start: nil)
      if stride.size > 1
        raise ArgumentError, "wrong number of arguments (given #{stride.size + 3}, expected 3..4)"
      end
      file = Camera.string_arg(path).to_s    # .to_s: see string_arg
      w = Camera.integer_arg(width)
      h = Camera.integer_arg(height)
      s = stride.empty? ? 0 : Camera.integer_arg(stride[0])
      GPU.raise_last if GPU::CamNative.gpu_cam_check_size(w, h) != 0
      s = w * 2 if stride.empty?
      GPU.raise_last if GPU::CamNative.gpu_cam_check_frame(w, h, s) != 0
      timed = fps.nil? ? 0 : 1
      GPU.raise_last if GPU::CamNative.gpu_cam_check_times(timed, start.nil? ? 0 : 1) != 0
      rate = 0.0
      first = 0.0
      if timed == 1
        rate = Camera.float_arg(fps)
        first = Camera.float_arg(start) unless start.nil?
      end
      Camera.wrap(self, GPU::CamNative.gpu_cam_open_file(file, w, h, s, timed, rate, first))
    end

    # GPU::Camera.v4l2?: whether devices can be opened (Linux).
    def self.v4l2?
      GPU::CamNative.gpu_cam_has_v4l2 != 0
    end

    # GPU::Camera.now: CLOCK_MONOTONIC in seconds, the clock of #timestamp.
    def self.now
      seconds = GPU::CamNative.gpu_cam_now
      GPU.raise_last if seconds.nan?
      seconds
    end

    # The camera that the core opened, as an object of `klass`, or the core's
    # failure raised. A failed open has closed everything already.
    def self.wrap(klass, handle)
      GPU.raise_last if handle.nil?
      cam = klass.allocate
      cam.adopt(handle)
      cam
    end

    # Takes the camera: it is closed and freed when the object is collected.
    # An object takes one camera, when it is made: with a second finalizer, a
    # camera would be freed twice.
    def adopt(handle)
      raise TypeError, "#{self.class} already has a camera" unless @handle.nil?
      @handle = handle
      ObjectSpace.define_finalizer(self, Camera.releaser(handle))
    end

    # The finalizer is made in a class method, so that it holds the handle and
    # not the camera.
    def self.releaser(handle)
      proc { GPU::CamNative.gpu_cam_release(handle) }
    end

    # dup and clone copy @handle, but not the finalizer: the copy would use the
    # camera that its original frees. So a copy has no camera, as an object of
    # allocate has none, and both raise at their first use, as in mruby.
    def initialize_copy(other)
      @handle = nil
    end
    private :initialize_copy

    # The handle, which every method reads through here. An object without a
    # camera raises the TypeError that mruby's DATA_GET_PTR raises.
    def checked_handle
      raise TypeError, "uninitialized #{self.class} (expected GPU::Camera)" if @handle.nil?
      @handle
    end
    private :checked_handle

    # #read_gray: the next frame's luma, a GPU::UInt8 of [height, width], or
    # nil after the last frame of a file. Whatever raises leaves the source as
    # it was. A closed camera is refused first, as in mruby.
    def read_gray
      h = checked_handle
      GPU.raise_last if GPU::CamNative.gpu_cam_check_open(h) != 0
      frame = GPU::CamNative.gpu_cam_read_gray(h)
      if frame.nil?
        return nil if GPU::CamNative.gpu_cam_at_end(h) != 0
        GPU.raise_last
      end
      GPU::NArray.wrap(GPU::UInt8, frame)
    end

    # #read_rgb(range: :full): the next frame's colors, a GPU::UInt8 of
    # [height, width, 3], or nil after the last frame of a file. range: is that
    # of the frame's Y, U and V, :full or :limited. The rest is as in read_gray.
    # The argument is read before the camera is looked at, so a wrong one raises
    # on a closed camera and at the end of a file too, and uses no frame up.
    def read_rgb(range: :full)
      wanted = Camera.range_arg(range)
      h = checked_handle
      GPU.raise_last if GPU::CamNative.gpu_cam_check_open(h) != 0
      frame = GPU::CamNative.gpu_cam_read_rgb_range(h, wanted)
      if frame.nil?
        return nil if GPU::CamNative.gpu_cam_at_end(h) != 0
        GPU.raise_last
      end
      GPU::NArray.wrap(GPU::UInt8, frame)
    end

    # #timestamp: when the last frame returned, by read_gray or read_rgb, was
    # captured, in seconds on CLOCK_MONOTONIC for a device, start + n / fps for
    # a recording; nil before the first frame and for a recording without fps.
    # Still known after close.
    def timestamp
      h = checked_handle
      return nil if GPU::CamNative.gpu_cam_timestamp_source(h) == GPU::CamNative::GPU_CAM_TIME_NONE
      GPU::CamNative.gpu_cam_timestamp(h)
    end

    # #timestamp_source: :driver, :host or :fps, where #timestamp comes from;
    # or nil.
    def timestamp_source
      source = GPU::CamNative.gpu_cam_timestamp_source(checked_handle)
      return :driver if source == GPU::CamNative::GPU_CAM_TIME_DRIVER
      return :host if source == GPU::CamNative::GPU_CAM_TIME_HOST
      return :fps if source == GPU::CamNative::GPU_CAM_TIME_FPS
      nil
    end

    # #width, #height: the size of the frames, also after close.
    def width
      GPU::CamNative.gpu_cam_width(checked_handle)
    end

    def height
      GPU::CamNative.gpu_cam_height(checked_handle)
    end

    # #rewind: read a file from its first frame again. Returns self.
    def rewind
      GPU.raise_last if GPU::CamNative.gpu_cam_rewind(checked_handle) != 0
      self
    end

    # #close: stop reading; the size and the last timestamp stay. Returns nil.
    def close
      GPU::CamNative.gpu_cam_close(checked_handle)
      nil
    end

    def closed?
      GPU::CamNative.gpu_cam_closed(checked_handle) != 0
    end

    # The arguments, read as mruby's mrb_get_args reads them, with its messages.

    # "z": a String without a NUL byte. Spinel compiles a method once for each
    # class of argument that a program gives it, and types this one's result
    # as its argument's class, even in a copy that can only raise. A program
    # that passes an Integer for a path (errors_test.rb does) would make the
    # :str argument of the core's function an Integer, which does not
    # compile. So the callers take `.to_s` of the result, which on a String is
    # the String itself, in both forms.
    def self.string_arg(v)
      if v.is_a?(String)
        raise ArgumentError, "string contains null byte" if v.include?("\0")
        return v
      end
      raise TypeError, "#{Camera.value_name(v)} cannot be converted to String"
    end

    # "i": an Integer that fits int64_t, or a finite Float that fits, cut
    # toward zero; else RangeError. Any other object raises TypeError.
    def self.integer_arg(v)
      if v.is_a?(Integer)
        raise RangeError, "integer out of range" unless Camera.int64?(v)
        return v
      end
      if v.is_a?(Float)
        if v.nan? || v.infinite?
          raise RangeError, "float #{v.nan? ? "NaN" : (v > 0 ? "Infinity" : "-Infinity")} out of range"
        end
        # FIXABLE_FLOAT in mruby/numeric.h
        raise RangeError, "integer out of range" unless v >= -9223372036854775808.0 && v < 9223372036854775808.0
        return v.to_i
      end
      raise TypeError, "#{Camera.value_name(v)} cannot be converted to Integer"
    end

    # mrb_as_float, which the binding for mruby reads fps: and start: with: a
    # Float, or an Integer as a Float. Any other object raises TypeError.
    def self.float_arg(v)
      return v.to_f if v.is_a?(Integer) || v.is_a?(Float)
      raise TypeError, "#{Camera.value_name(v)} cannot be converted to Float"
    end

    # The keyword range: of read_rgb, as the core's number. Only the two Symbols
    # are taken; a String is a TypeError.
    def self.range_arg(v)
      unless v.is_a?(Symbol)
        raise TypeError, "GPU::Camera#read_rgb: range: must be a Symbol, :full or :limited, got #{Camera.value_name(v)}"
      end
      return GPU::CamNative::GPU_CAM_RANGE_FULL if v == :full
      return GPU::CamNative::GPU_CAM_RANGE_LIMITED if v == :limited
      raise ArgumentError, "GPU::Camera#read_rgb: range: must be :full or :limited, got #{v.inspect}"
    end

    # A value as mruby's messages name it (%Y): nil, true and false as
    # themselves, anything else by its class.
    def self.value_name(v)
      return v.inspect if v.nil? || v == true || v == false
      v.class.to_s
    end

    # Whether an Integer fits the int64_t of the core's functions.
    def self.int64?(n)
      n >= -9223372036854775807 - 1 && n <= 9223372036854775807
    end
  end

  # Spinel runs no final functions of gems, as mruby does. The core gives the
  # pipeline of read_rgb back here, while there is a device: at_exit runs the
  # blocks in the reverse order of their registration, so this runs before
  # gpu_narray.rb's and gpu_runtime.rb's, which shuts the device down.
  at_exit { GPU::CamNative.gpu_cam_shutdown }
end
