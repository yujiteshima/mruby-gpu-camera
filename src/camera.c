/* camera.c -- GPU::Camera, the binding for mruby: frames as GPU arrays.
 *
 *   GPU::Camera.open(device, width, height)     -> GPU::Camera   (V4L2, Linux)
 *   GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: nil)
 *                                               -> GPU::Camera   (recorded YUYV)
 *   GPU::Camera.v4l2?                           -> true or false
 *   GPU::Camera.now                             -> Float: CLOCK_MONOTONIC, in seconds
 *   cam.read_gray  -> GPU::UInt8 of shape [height, width], or nil after the last frame of a file
 *   cam.read_rgb(range: :full)
 *                  -> GPU::UInt8 of shape [height, width, 3], or nil after the last frame of a file;
 *                     range: is that of the frame's Y, U and V, :full or :limited
 *   cam.timestamp  -> Float: when the last frame returned was captured, on that clock; or nil
 *   cam.timestamp_source -> :driver, :host or :fps: where that time comes from; or nil
 *   cam.width, cam.height, cam.rewind, cam.close, cam.closed?
 *
 * What a method does is the core's (src/core/, gpu_camera_core.h): opening a
 * device or a file, reading a frame's luma or its colors into a new buffer,
 * the times, and every check and message about a device, a file, a size or a
 * time. What is here needs mruby: reading the arguments and the keywords fps:,
 * start: and range:, the class GPU::UInt8 that a frame is wrapped in, nil at
 * the end of a file, the Symbols of range: and timestamp_source, and raising
 * what the core reports, with gpu_mrb_raise_last().
 *
 * read_gray and read_rgb make buffers in the core, and the runtime's core may
 * then run a GC to make room. gpu_mrb_collect_for() names the state it runs
 * on. The camera passed to the core is `self`, which the GC sees.
 */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L   /* as in the core, which the simulated build includes */
#endif

#include <gpu_runtime.h>
#include <mruby/class.h>
#include <mruby/data.h>
#include <math.h>
#include <stdio.h>

/* test/capi builds this file a second time, with CAMERA_V4L2_SIMULATED, as
 * GPUCameraTest::SimCamera: the same class over a simulated driver and its
 * clock (test/capi/src/sim_camera.c, whose sim_capture.h renames the capture
 * code, the clock and the names of the class), so that reading from a device
 * is tested without a camera, on every system. That build takes the core's
 * camera code in as well, under the names below, so that it calls the
 * simulated capture code and clock; the core that GPU::Camera calls is not
 * touched. The conversion to RGB (yuyv_rgb.c) is not built again: both use
 * the same one. A function added to gpu_camera_core.h is added here too, or
 * the build with test/capi links it twice. */
#ifdef CAMERA_V4L2_SIMULATED
#define gpu_cam_api_version      sim_gpu_cam_api_version
#define gpu_cam_check_core       sim_gpu_cam_check_core
#define gpu_cam_shutdown         sim_gpu_cam_shutdown
#define gpu_cam_has_v4l2         sim_gpu_cam_has_v4l2
#define gpu_cam_now              sim_gpu_cam_now
#define gpu_cam_check_size       sim_gpu_cam_check_size
#define gpu_cam_check_frame      sim_gpu_cam_check_frame
#define gpu_cam_check_times      sim_gpu_cam_check_times
#define gpu_cam_check_timeline   sim_gpu_cam_check_timeline
#define gpu_cam_check_device     sim_gpu_cam_check_device
#define gpu_cam_open             sim_gpu_cam_open
#define gpu_cam_open_file        sim_gpu_cam_open_file
#define gpu_cam_check_open       sim_gpu_cam_check_open
#define gpu_cam_read_gray        sim_gpu_cam_read_gray
#define gpu_cam_read_rgb         sim_gpu_cam_read_rgb
#define gpu_cam_read_rgb_range   sim_gpu_cam_read_rgb_range
#define gpu_cam_at_end           sim_gpu_cam_at_end
#define gpu_cam_rewind           sim_gpu_cam_rewind
#define gpu_cam_width            sim_gpu_cam_width
#define gpu_cam_height           sim_gpu_cam_height
#define gpu_cam_timestamp_source sim_gpu_cam_timestamp_source
#define gpu_cam_timestamp        sim_gpu_cam_timestamp
#define gpu_cam_close            sim_gpu_cam_close
#define gpu_cam_closed           sim_gpu_cam_closed
#define gpu_cam_release          sim_gpu_cam_release
#include "gpu_camera_core.c"
#else
#include "gpu_camera_core.h"
#endif

#ifndef CAMERA_MODULE_NAME
#define CAMERA_MODULE_NAME "GPU"
#define CAMERA_CLASS_NAME  "Camera"
#endif

static void camera_free(mrb_state *mrb, void *p) {
  (void)mrb;
  gpu_cam_release((gpu_camera *)p);   /* closes it first; NULL is ignored */
}

static const struct mrb_data_type camera_type = { "GPU::Camera", camera_free };

static struct RClass *gpu_module(mrb_state *mrb) {
  return mrb_module_get(mrb, "GPU");
}

/* The class of a frame. mruby-gpu-narray defines it; it is looked up when a
 * frame is read, as the array contract says. */
static struct RClass *uint8_class(mrb_state *mrb) {
  struct RClass *gpu = gpu_module(mrb);
  if (!mrb_class_defined_under(mrb, gpu, "UInt8")) {
    mrb_raise(mrb, E_NAME_ERROR,
              "GPU::UInt8 is not defined: GPU::Camera needs a mruby-gpu-narray with integer dtypes");
  }
  struct RClass *klass = mrb_class_get_under(mrb, gpu, "UInt8");
  /* gpu_rt_buffer_wrap() would raise for a class that cannot hold a buffer,
   * and the buffer made for it would be lost. So check before making one. */
  if (MRB_INSTANCE_TT(klass) != MRB_TT_CDATA) {
    mrb_raise(mrb, E_TYPE_ERROR, "GPU::UInt8 is not an array class of mruby-gpu-narray");
  }
  return klass;
}

/* A new camera object of `klass` that holds no camera yet. It is made before
 * the core opens one, so that nothing can raise between the core's return
 * and camera_set(), which would lose the open camera. What the core refuses
 * before it opens anything is refused before this, so that only an open
 * that tried the device or the file leaves an object, as it always was. */
static struct RData *camera_alloc(mrb_state *mrb, mrb_value klass) {
  return mrb_data_object_alloc(mrb, mrb_class_ptr(klass), NULL, &camera_type);
}

/* The object, holding the camera that the core opened, or the core's failure
 * raised. A failed open has closed everything already. */
static mrb_value camera_set(mrb_state *mrb, struct RData *data, gpu_camera *cam) {
  if (!cam) gpu_mrb_raise_last(mrb);
  data->data = cam;
  return mrb_obj_value(data);
}

/* The camera of `self`. An object that holds none was made for an open that
 * failed at the device or the file, and only ObjectSpace can reach it: it is
 * refused as mruby refuses an object made by allocate. */
static gpu_camera *camera_get(mrb_state *mrb, mrb_value self) {
  gpu_camera *cam = DATA_GET_PTR(mrb, self, &camera_type, gpu_camera);
  if (!cam) {
    mrb_raisef(mrb, E_TYPE_ERROR, "uninitialized %t (expected %s)", self, camera_type.struct_name);
  }
  return cam;
}

/* ---- GPU::Camera.open(device, width, height) ---- */
static mrb_value camera_s_open(mrb_state *mrb, mrb_value klass) {
  const char *dev;
  mrb_int width, height;
  mrb_get_args(mrb, "zii", &dev, &width, &height);
  if (gpu_cam_check_device(dev, (int64_t)width, (int64_t)height) != 0) gpu_mrb_raise_last(mrb);
  struct RData *data = camera_alloc(mrb, klass);
  return camera_set(mrb, data, gpu_cam_open(dev, (int64_t)width, (int64_t)height));
}

/* ---- GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: nil) ----
 *
 * The file is raw YUYV, frame after frame, with no header: what
 * `v4l2-ctl --stream-to=FILE` and `ffmpeg -f rawvideo -pix_fmt yuyv422` write.
 * So the caller gives the size, and the stride when the rows are padded (a
 * recording from a device whose bytesperline is more than 2 * width).
 *
 * It carries no times either. With `fps`, frame n has the timestamp
 * start + n / fps; without it, the frames have none, and `start` is refused.
 * The limits on both are in frame_time.h.
 *
 * The arguments are checked in the order they always were: the size, the
 * stride, then the keywords, all before the object is made, then the file. */
static mrb_value camera_s_open_file(mrb_state *mrb, mrb_value klass) {
  const char *path;
  mrb_int width, height, stride = 0;
  mrb_bool stride_given = FALSE;
  mrb_sym kw_names[2] = { mrb_intern_lit(mrb, "fps"), mrb_intern_lit(mrb, "start") };
  mrb_value kw_values[2];
  const mrb_kwargs kwargs = { 2, 0, kw_names, kw_values, NULL };
  mrb_get_args(mrb, "zii|i?:", &path, &width, &height, &stride, &stride_given, &kwargs);
  if (gpu_cam_check_size((int64_t)width, (int64_t)height) != 0) gpu_mrb_raise_last(mrb);
  if (!stride_given) stride = width * 2;   /* the width is at most GPU_CAM_MAX_EXTENT now */
  if (gpu_cam_check_frame((int64_t)width, (int64_t)height, (int64_t)stride) != 0) gpu_mrb_raise_last(mrb);

  mrb_bool fps_given   = !mrb_undef_p(kw_values[0]) && !mrb_nil_p(kw_values[0]);
  mrb_bool start_given = !mrb_undef_p(kw_values[1]) && !mrb_nil_p(kw_values[1]);
  if (gpu_cam_check_times(fps_given, start_given) != 0) gpu_mrb_raise_last(mrb);
  double fps = 0.0, start = 0.0;
  if (fps_given) {
    fps   = (double)mrb_as_float(mrb, kw_values[0]);
    start = start_given ? (double)mrb_as_float(mrb, kw_values[1]) : 0.0;
    if (gpu_cam_check_timeline(fps, start) != 0) gpu_mrb_raise_last(mrb);
  }

  struct RData *data = camera_alloc(mrb, klass);
  return camera_set(mrb, data, gpu_cam_open_file(path, (int64_t)width, (int64_t)height, (int64_t)stride,
                                                 fps_given ? 1 : 0, fps, start));
}

/* ---- GPU::Camera.v4l2? ---- */
static mrb_value camera_s_v4l2_p(mrb_state *mrb, mrb_value klass) {
  (void)mrb; (void)klass;
  return mrb_bool_value(gpu_cam_has_v4l2() != 0);
}

/* ---- GPU::Camera.now -> Float ----
 *
 * CLOCK_MONOTONIC in seconds: the clock of cam.timestamp. A program stamps
 * what it reads from another sensor with it, to line that up with frames. */
static mrb_value camera_s_now(mrb_state *mrb, mrb_value klass) {
  (void)klass;
  double seconds = gpu_cam_now();
  if (isnan(seconds)) gpu_mrb_raise_last(mrb);
  return mrb_float_value(mrb, (mrb_float)seconds);
}

/* ---- cam.read_gray               -> GPU::UInt8 [height, width], or nil ----
 * ---- cam.read_rgb(range: :full)  -> GPU::UInt8 [height, width, 3], or nil ----
 *
 * Whatever raises here leaves the source as it was: a file stays at the same
 * frame, and a device has every buffer back. The timestamp changes only when
 * a frame is returned. */

/* What both do before the core reads: the camera of `self`, and the class of
 * its frame in `klass`. A closed camera is refused before GPU::UInt8 is
 * looked at, as it always was. */
static gpu_camera *before_read(mrb_state *mrb, mrb_value self, struct RClass **klass) {
  gpu_camera *cam = camera_get(mrb, self);
  if (gpu_cam_check_open(cam) != 0) gpu_mrb_raise_last(mrb);
  *klass = uint8_class(mrb);
  gpu_mrb_collect_for(mrb);
  return cam;
}

/* And after it: the core's buffer as an array, or nil at the end of a file. */
static mrb_value after_read(mrb_state *mrb, gpu_camera *cam, struct RClass *klass, gpu_core_buffer *buf) {
  if (!buf) {
    if (gpu_cam_at_end(cam)) return mrb_nil_value();
    gpu_mrb_raise_last(mrb);
  }
  return gpu_rt_buffer_wrap(mrb, klass, buf);   /* the GC owns it now */
}

static mrb_value camera_read_gray(mrb_state *mrb, mrb_value self) {
  struct RClass *klass;
  gpu_camera *cam = before_read(mrb, self, &klass);
  return after_read(mrb, cam, klass, gpu_cam_read_gray(cam));
}

/* The keyword range: as the core's number, :full when it is not given. Only
 * the two Symbols are taken; a String is a TypeError. */
static long range_arg(mrb_state *mrb) {
  mrb_sym kw_names[1] = { mrb_intern_lit(mrb, "range") };
  mrb_value range;
  const mrb_kwargs kwargs = { 1, 0, kw_names, &range, NULL };
  mrb_get_args(mrb, ":", &kwargs);
  if (mrb_undef_p(range)) return GPU_CAM_RANGE_FULL;
  if (!mrb_symbol_p(range)) {
    mrb_raisef(mrb, E_TYPE_ERROR,
               "GPU::Camera#read_rgb: range: must be a Symbol, :full or :limited, got %Y", range);
  }
  if (mrb_symbol(range) == mrb_intern_lit(mrb, "full")) return GPU_CAM_RANGE_FULL;
  if (mrb_symbol(range) != mrb_intern_lit(mrb, "limited")) {
    mrb_raisef(mrb, E_ARGUMENT_ERROR,
               "GPU::Camera#read_rgb: range: must be :full or :limited, got %!v", range);
  }
  return GPU_CAM_RANGE_LIMITED;
}

/* The argument is read before the camera is looked at, so a wrong one raises
 * on a closed camera and at the end of a file too, and uses no frame up. */
static mrb_value camera_read_rgb(mrb_state *mrb, mrb_value self) {
  long range = range_arg(mrb);
  struct RClass *klass;
  gpu_camera *cam = before_read(mrb, self, &klass);
  return after_read(mrb, cam, klass, gpu_cam_read_rgb_range(cam, range));
}

/* ---- cam.timestamp -> Float, or nil ----
 *
 * When the last frame returned, by read_gray or read_rgb, was captured:
 * seconds on CLOCK_MONOTONIC for a device, start + n / fps for a recording.
 * nil before the first frame, and for a recording that was opened without
 * fps. Like the size, it is still known after close. */
static mrb_value camera_timestamp(mrb_state *mrb, mrb_value self) {
  gpu_camera *cam = camera_get(mrb, self);
  if (gpu_cam_timestamp_source(cam) == GPU_CAM_TIME_NONE) return mrb_nil_value();
  return mrb_float_value(mrb, (mrb_float)gpu_cam_timestamp(cam));
}

/* ---- cam.timestamp_source -> :driver, :host, :fps, or nil ----
 *
 * :driver  the V4L2 buffer's timestamp
 * :host    the driver's timestamp is not a time on CLOCK_MONOTONIC: the clock
 *          was read when the frame was taken from the driver, so the time is
 *          late
 * :fps     a recording: computed from the frame's number */
static mrb_value camera_timestamp_source(mrb_state *mrb, mrb_value self) {
  switch (gpu_cam_timestamp_source(camera_get(mrb, self))) {
  case GPU_CAM_TIME_DRIVER: return mrb_symbol_value(mrb_intern_lit(mrb, "driver"));
  case GPU_CAM_TIME_HOST:   return mrb_symbol_value(mrb_intern_lit(mrb, "host"));
  case GPU_CAM_TIME_FPS:    return mrb_symbol_value(mrb_intern_lit(mrb, "fps"));
  default:                  return mrb_nil_value();
  }
}

/* ---- cam.width / cam.height: the size of the frames, also after close ---- */
static mrb_value camera_width(mrb_state *mrb, mrb_value self) {
  return mrb_fixnum_value((mrb_int)gpu_cam_width(camera_get(mrb, self)));
}

static mrb_value camera_height(mrb_state *mrb, mrb_value self) {
  return mrb_fixnum_value((mrb_int)gpu_cam_height(camera_get(mrb, self)));
}

/* ---- cam.rewind: read a file from its first frame again ---- */
static mrb_value camera_rewind(mrb_state *mrb, mrb_value self) {
  if (gpu_cam_rewind(camera_get(mrb, self)) != 0) gpu_mrb_raise_last(mrb);
  return self;
}

/* ---- cam.close / cam.closed? ---- */
static mrb_value camera_close(mrb_state *mrb, mrb_value self) {
  gpu_cam_close(camera_get(mrb, self));
  return mrb_nil_value();
}

static mrb_value camera_closed_p(mrb_state *mrb, mrb_value self) {
  return mrb_bool_value(gpu_cam_closed(camera_get(mrb, self)) != 0);
}

void mrb_mruby_gpu_camera_gem_init(mrb_state *mrb) {
  /* Written against version 0.1 of the runtime's C API, and against the
   * runtime's core whose copy is src/core/gpu_core.h. A failure here is
   * printed too: mruby may not show an exception raised while it opens. */
  gpu_rt_require(mrb, 0, 1);
  if (gpu_cam_check_core() != 0) {
    fprintf(stderr, "mruby-gpu-camera: %s\n", gpu_core_last_error_message());
    gpu_mrb_raise_last(mrb);
  }

  struct RClass *mod = mrb_define_module(mrb, CAMERA_MODULE_NAME);
  struct RClass *cam = mrb_define_class_under(mrb, mod, CAMERA_CLASS_NAME, mrb->object_class);
  MRB_SET_INSTANCE_TT(cam, MRB_TT_CDATA);
#ifndef CAMERA_V4L2_SIMULATED
  /* GPU::Camera::Error: a device or a file that cannot be opened or read,
   * which the core reports as GPU_CORE_CAMERA. gpu_mrb_raise_last() raises
   * it by this name, for GPUCameraTest::SimCamera too. */
  mrb_define_class_under(mrb, cam, "Error", mrb->eStandardError_class);
#endif

  /* A camera is made by open or open_file. */
  mrb_undef_class_method(mrb, cam, "new");
  mrb_define_class_method(mrb, cam, "open",      camera_s_open,      MRB_ARGS_REQ(3));
  mrb_define_class_method(mrb, cam, "open_file", camera_s_open_file, MRB_ARGS_ARG(3, 1) | MRB_ARGS_KEY(2, 0));
  mrb_define_class_method(mrb, cam, "v4l2?",     camera_s_v4l2_p,    MRB_ARGS_NONE());
  mrb_define_class_method(mrb, cam, "now",       camera_s_now,       MRB_ARGS_NONE());

  mrb_define_method(mrb, cam, "read_gray", camera_read_gray, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "read_rgb",  camera_read_rgb,  MRB_ARGS_KEY(1, 0));
  mrb_define_method(mrb, cam, "timestamp", camera_timestamp, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "timestamp_source", camera_timestamp_source, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "width",     camera_width,     MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "height",    camera_height,    MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "rewind",    camera_rewind,    MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "close",     camera_close,     MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "closed?",   camera_closed_p,  MRB_ARGS_NONE());
}

/* mruby runs gem finals in reverse dependency order, so this runs before
 * mruby-gpu-runtime's final, which drops the batch and tears the device
 * down: the core gives its pipeline back while there is a device. */
void mrb_mruby_gpu_camera_gem_final(mrb_state *mrb) {
  (void)mrb;
  gpu_cam_shutdown();
}
