/* camera.c -- GPU::Camera: frames as GPU arrays.
 *
 *   GPU::Camera.open(device, width, height)     -> GPU::Camera   (V4L2, Linux)
 *   GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: 0.0)
 *                                               -> GPU::Camera   (recorded YUYV)
 *   GPU::Camera.v4l2?                           -> true or false
 *   GPU::Camera.now                             -> Float: CLOCK_MONOTONIC, in seconds
 *   cam.read_gray  -> GPU::UInt8 of shape [height, width], or nil after the last frame of a file
 *   cam.timestamp  -> Float: when the frame of the last read_gray was captured, on that clock; or nil
 *   cam.timestamp_source -> :driver, :host or :fps: where that time comes from; or nil
 *   cam.width, cam.height, cam.rewind, cam.close, cam.closed?
 *
 * A frame arrives as YUYV, from the driver's mmap buffer or from a file. Its
 * luma is written straight into the mapped memory of a new runtime buffer
 * (src/yuyv_luma.h); no Ruby String is made on the way.
 */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L   /* fileno() and fseeko() under strict C99 */
#endif

#include <gpu_runtime.h>
#include <mruby/class.h>
#include <mruby/data.h>
#include <mruby/error.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#include "frame_time.h"
#include "v4l2_capture.h"
#include "yuyv_luma.h"

/* Devices can be opened on Linux. test/capi builds this file a second time,
 * with CAMERA_V4L2_SIMULATED, as GPUCameraTest::SimCamera: the same class over
 * a simulated driver, so that reading from a device is tested without a
 * camera, on every system. Only the names below differ there. */
#if defined(__linux__) || defined(CAMERA_V4L2_SIMULATED)
#define CAMERA_HAS_V4L2 1
#endif
#ifndef CAMERA_MODULE_NAME
#define CAMERA_MODULE_NAME "GPU"
#define CAMERA_CLASS_NAME  "Camera"
#endif

/* The largest width or height accepted. It keeps width * height * 2 far from
 * overflow, and no camera is near it. */
#define CAMERA_MAX_EXTENT 16384

typedef enum camera_kind {
  CAMERA_CLOSED = 0,
  CAMERA_DEVICE,   /* a V4L2 device */
  CAMERA_FILE      /* a file of raw YUYV frames */
} camera_kind;

/* Where the time of a frame comes from. */
typedef enum camera_time_source {
  CAMERA_TIME_NONE = 0,   /* no frame has been read, or the frames have no times */
  CAMERA_TIME_DRIVER,     /* the timestamp of the V4L2 buffer */
  CAMERA_TIME_HOST,       /* the clock, read when the frame was taken from the driver */
  CAMERA_TIME_FPS         /* a recording: start + n / fps */
} camera_time_source;

typedef struct camera {
  camera_kind kind;
  uint32_t    width;
  uint32_t    height;
  FILE       *fp;        /* CAMERA_FILE */
  uint8_t    *scratch;   /* CAMERA_FILE: one YUYV frame, stride * height bytes */
  size_t      stride;    /* CAMERA_FILE: bytes from one row to the next */
  size_t      frames;    /* CAMERA_FILE: how many the file holds */
  size_t      next;      /* CAMERA_FILE: the frame the next read returns */
  camera_timeline    timeline;     /* CAMERA_FILE: the times of its frames, if it was given a frame rate */
  double             timestamp;    /* when the last frame returned was captured, in seconds */
  camera_time_source time_source;  /* where `timestamp` comes from; CAMERA_TIME_NONE while there is none */
#ifdef CAMERA_HAS_V4L2
  camera_v4l2 v4l2;      /* CAMERA_DEVICE */
#endif
} camera;

static void camera_shutdown(mrb_state *mrb, camera *cam) {
#ifdef CAMERA_HAS_V4L2
  if (cam->kind == CAMERA_DEVICE) camera_v4l2_close(&cam->v4l2);
#endif
  if (cam->fp) fclose(cam->fp);
  cam->fp = NULL;
  if (cam->scratch) mrb_free(mrb, cam->scratch);
  cam->scratch = NULL;
  cam->kind = CAMERA_CLOSED;
}

static void camera_free(mrb_state *mrb, void *p) {
  if (!p) return;
  camera_shutdown(mrb, (camera *)p);
  mrb_free(mrb, p);
}

static const struct mrb_data_type camera_type = { "GPU::Camera", camera_free };

static struct RClass *gpu_module(mrb_state *mrb) {
  return mrb_module_get(mrb, "GPU");
}

/* GPU::Camera::Error: a device or a file that cannot be opened or read. */
static struct RClass *camera_error(mrb_state *mrb) {
  return mrb_class_get_under(mrb, mrb_class_get_under(mrb, gpu_module(mrb), "Camera"), "Error");
}

#ifdef CAMERA_V4L2_SIMULATED
/* Set by the test to make the next copy into a buffer raise, as a failed
 * mapping would. */
extern int sim_fail_next_copy;
#endif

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

/* A new, closed camera object. Whatever is opened into it afterwards is
 * released by the GC if a later step raises. */
static mrb_value camera_alloc(mrb_state *mrb, mrb_value klass, camera **out) {
  camera *cam = (camera *)mrb_calloc(mrb, 1, sizeof(camera));
  struct RData *data = mrb_data_object_alloc(mrb, mrb_class_ptr(klass), cam, &camera_type);
  *out = cam;
  return mrb_obj_value(data);
}

/* Raise GPU::Camera::Error for a failed open_file, with the file closed first:
 * the camera object lives until the GC finds it, and a program that tries
 * many files must not run out of descriptors meanwhile. */
static void open_file_failed(mrb_state *mrb, camera *cam, const char *path, const char *reason) {
  camera_shutdown(mrb, cam);
  mrb_raisef(mrb, camera_error(mrb), "GPU::Camera.open_file: %s: %s", path, reason);
}

static void check_size(mrb_state *mrb, mrb_int width, mrb_int height) {
  if (width < 2 || height < 1 || width > CAMERA_MAX_EXTENT || height > CAMERA_MAX_EXTENT) {
    mrb_raisef(mrb, E_ARGUMENT_ERROR, "a frame of %ix%i: the width must be 2..%d and the height 1..%d",
               width, height, CAMERA_MAX_EXTENT, CAMERA_MAX_EXTENT);
  }
  if (width % 2 != 0) {
    mrb_raisef(mrb, E_ARGUMENT_ERROR, "a frame of %ix%i: YUYV needs an even width", width, height);
  }
}

static camera *camera_get(mrb_state *mrb, mrb_value self) {
  return DATA_GET_PTR(mrb, self, &camera_type, camera);
}

static camera *camera_get_open(mrb_state *mrb, mrb_value self) {
  camera *cam = camera_get(mrb, self);
  if (cam->kind == CAMERA_CLOSED) mrb_raise(mrb, camera_error(mrb), "the camera is closed");
  return cam;
}

/* ---- GPU::Camera.open(device, width, height) ---- */
static mrb_value camera_s_open(mrb_state *mrb, mrb_value klass) {
  const char *dev;
  mrb_int width, height;
  mrb_get_args(mrb, "zii", &dev, &width, &height);
  check_size(mrb, width, height);

#ifdef CAMERA_HAS_V4L2
  camera *cam;
  mrb_value obj = camera_alloc(mrb, klass, &cam);
  if (camera_v4l2_open(&cam->v4l2, dev, (uint32_t)width, (uint32_t)height) < 0) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera.open: %s: %s", dev, cam->v4l2.error);
  }
  cam->kind   = CAMERA_DEVICE;
  cam->width  = cam->v4l2.width;    /* the driver's choice, which may differ */
  cam->height = cam->v4l2.height;
  return obj;
#else
  mrb_raisef(mrb, camera_error(mrb),
             "GPU::Camera.open: %s: devices are read through V4L2, which this system does not have; "
             "GPU::Camera.open_file reads recorded frames", dev);
  return mrb_nil_value();
#endif
}

/* ---- GPU::Camera.open_file(path, width, height, stride = 2 * width, fps: nil, start: 0.0) ----
 *
 * The file is raw YUYV, frame after frame, with no header: what
 * `v4l2-ctl --stream-to=FILE` and `ffmpeg -f rawvideo -pix_fmt yuyv422` write.
 * So the caller gives the size, and the stride when the rows are padded (a
 * recording from a device whose bytesperline is more than 2 * width).
 *
 * It carries no times either. With `fps`, frame n has the timestamp
 * start + n / fps; without it, the frames have none, and `start` is refused.
 * The limits on both are in frame_time.h. */
static mrb_value camera_s_open_file(mrb_state *mrb, mrb_value klass) {
  const char *path;
  mrb_int width, height, stride = 0;
  mrb_bool stride_given = FALSE;
  mrb_sym kw_names[2] = { mrb_intern_lit(mrb, "fps"), mrb_intern_lit(mrb, "start") };
  mrb_value kw_values[2];
  const mrb_kwargs kwargs = { 2, 0, kw_names, kw_values, NULL };
  mrb_get_args(mrb, "zii|i?:", &path, &width, &height, &stride, &stride_given, &kwargs);
  check_size(mrb, width, height);
  if (!stride_given) stride = width * 2;
  if (stride < width * 2 || stride > CAMERA_MAX_EXTENT * 4) {
    mrb_raisef(mrb, E_ARGUMENT_ERROR, "a stride of %i bytes: a row of %i pixels needs %i..%d",
               stride, width, width * 2, CAMERA_MAX_EXTENT * 4);
  }

  /* The times, before anything is opened: these can raise. */
  camera_timeline timeline = { 0, 0.0, 0.0 };
  mrb_bool fps_given   = !mrb_undef_p(kw_values[0]) && !mrb_nil_p(kw_values[0]);
  mrb_bool start_given = !mrb_undef_p(kw_values[1]) && !mrb_nil_p(kw_values[1]);
  if (start_given && !fps_given) {
    mrb_raise(mrb, E_ARGUMENT_ERROR,
              "GPU::Camera.open_file: start: is the time of the first frame, and needs fps: for the frames after it");
  }
  if (fps_given) {
    double fps   = (double)mrb_as_float(mrb, kw_values[0]);
    double start = start_given ? (double)mrb_as_float(mrb, kw_values[1]) : 0.0;
    char why[CAMERA_TIME_ERROR_SIZE];
    if (camera_timeline_set(&timeline, fps, start, why, sizeof(why)) < 0) {
      mrb_raisef(mrb, E_ARGUMENT_ERROR, "GPU::Camera.open_file: %s", why);
    }
  }

  camera *cam;
  mrb_value obj = camera_alloc(mrb, klass, &cam);
  cam->fp = fopen(path, "rb");
  if (!cam->fp) {
    int err = errno;
    open_file_failed(mrb, cam, path, strerror(err));
  }

  struct stat st;
  if (fstat(fileno(cam->fp), &st) != 0) {
    int err = errno;
    open_file_failed(mrb, cam, path, strerror(err));
  }
  if (!S_ISREG(st.st_mode)) open_file_failed(mrb, cam, path, "not a regular file");

  size_t frame = (size_t)stride * (size_t)height;
  if (st.st_size == 0 || (size_t)st.st_size % frame != 0) {
    camera_shutdown(mrb, cam);
    mrb_raisef(mrb, camera_error(mrb),
               "GPU::Camera.open_file: %s: %i bytes is not a whole number of %ix%i YUYV frames (%i bytes each)",
               path, (mrb_int)st.st_size, width, height, (mrb_int)frame);
  }

  char why[CAMERA_TIME_ERROR_SIZE];
  if (camera_timeline_check(&timeline, (uint64_t)((size_t)st.st_size / frame), why, sizeof(why)) < 0) {
    camera_shutdown(mrb, cam);
    mrb_raisef(mrb, E_ARGUMENT_ERROR, "GPU::Camera.open_file: %s: %s", path, why);
  }

  cam->scratch = (uint8_t *)mrb_malloc(mrb, frame);
  cam->width   = (uint32_t)width;
  cam->height  = (uint32_t)height;
  cam->stride  = (size_t)stride;
  cam->frames  = (size_t)st.st_size / frame;
  cam->next    = 0;
  cam->timeline = timeline;
  cam->kind    = CAMERA_FILE;
  return obj;
}

/* ---- GPU::Camera.v4l2? ---- */
static mrb_value camera_s_v4l2_p(mrb_state *mrb, mrb_value klass) {
#ifdef CAMERA_HAS_V4L2
  return mrb_true_value();
#else
  return mrb_false_value();
#endif
}

/* ---- GPU::Camera.now -> Float ----
 *
 * CLOCK_MONOTONIC in seconds: the clock of cam.timestamp. A program stamps
 * what it reads from another sensor with it, to line that up with frames. */
static mrb_value camera_s_now(mrb_state *mrb, mrb_value klass) {
  double seconds;
  char why[CAMERA_TIME_ERROR_SIZE];
  if (camera_time_now(&seconds, why, sizeof(why)) < 0) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera.now: %s", why);
  }
  return mrb_float_value(mrb, (mrb_float)seconds);
}

/* What luma_into_buffer() needs. */
typedef struct luma_copy {
  gpu_rt_buffer *buf;
  const uint8_t *yuyv;
  size_t         stride;
  uint32_t       width;
  uint32_t       height;
} luma_copy;

/* Map the buffer, write the luma into it, unmap. The mapping can raise. */
static mrb_value luma_into_buffer(mrb_state *mrb, void *userdata) {
  luma_copy *c = (luma_copy *)userdata;
#ifdef CAMERA_V4L2_SIMULATED
  if (sim_fail_next_copy) {
    sim_fail_next_copy = 0;
    mrb_raise(mrb, gpu_rt_error_class(mrb, GPU_RT_ERROR_OUT_OF_MEMORY), "simulated: the buffer could not be mapped");
  }
#endif
  uint8_t *luma = (uint8_t *)gpu_rt_buffer_map(mrb, c->buf);
  camera_yuyv_luma(c->yuyv, c->stride, luma, c->width, c->height);
  gpu_rt_buffer_unmap(mrb, c->buf);
  return mrb_nil_value();
}

/* ---- cam.read_gray -> GPU::UInt8 [height, width], or nil ----
 *
 * Whatever raises here leaves the source as it was: a file stays at the same
 * frame, and a device has every buffer back. The timestamp changes only when
 * a frame is returned. */
static mrb_value camera_read_gray(mrb_state *mrb, mrb_value self) {
  camera *cam = camera_get_open(mrb, self);
  struct RClass *klass = uint8_class(mrb);
  gpu_rt_context *ctx = gpu_rt_context_get(mrb);

  luma_copy copy = { .width = cam->width, .height = cam->height };

  if (cam->kind == CAMERA_FILE) {
    if (cam->next >= cam->frames) return mrb_nil_value();
    /* The frame is read at its own offset, and `next` moves only at the end,
     * so a raise below does not use the frame up. */
    size_t frame = cam->stride * cam->height;
    errno = 0;
    size_t n = 0;
    if (fseeko(cam->fp, (off_t)(cam->next * frame), SEEK_SET) == 0) {
      n = fread(cam->scratch, 1, frame, cam->fp);
    }
    if (n != frame) {
      int err = errno;
      if (ferror(cam->fp) || err != 0) {
        clearerr(cam->fp);
        mrb_raisef(mrb, camera_error(mrb), "GPU::Camera#read_gray: reading frame %i: %s",
                   (mrb_int)cam->next, strerror(err ? err : EIO));
      }
      mrb_raisef(mrb, camera_error(mrb),
                 "GPU::Camera#read_gray: the file ended after %i of the %i bytes of frame %i; it was %i frames long when it was opened",
                 (mrb_int)n, (mrb_int)frame, (mrb_int)cam->next, (mrb_int)cam->frames);
    }
    copy.yuyv   = cam->scratch;
    copy.stride = cam->stride;
  }

  /* The buffer is made before a device's frame is taken, so that a failure
   * to make it (GPU::OutOfMemoryError) holds no frame. */
  gpu_rt_buffer_desc desc = {
    .usage = GPU_RT_BUFFER_STORAGE,
    .dtype = GPU_RT_DTYPE_UINT8,
    .ndim  = 2,
    .shape = { cam->height, cam->width },
  };
  copy.buf = gpu_rt_buffer_create(mrb, ctx, &desc);
  mrb_value frame = gpu_rt_buffer_wrap(mrb, klass, copy.buf);   /* the GC owns it now */

  if (cam->kind == CAMERA_FILE) {
    luma_into_buffer(mrb, &copy);
    if (cam->timeline.timed) {
      cam->timestamp   = camera_timeline_at(&cam->timeline, (uint64_t)cam->next);
      cam->time_source = CAMERA_TIME_FPS;
    }
    cam->next++;
    return frame;
  }

#ifdef CAMERA_HAS_V4L2
  if (camera_v4l2_capture(&cam->v4l2, &copy.yuyv) < 0) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera#read_gray: %s", cam->v4l2.error);
  }
  copy.stride = cam->v4l2.stride;

  /* The driver's frame is held from here. The copy is the only step that can
   * raise, so it runs protected, and the frame goes back either way: a frame
   * left held would take a buffer from the driver, and the next read would
   * return an old frame from the remaining ones. The buffer is not mapped
   * while waiting for the frame, because GPU.profile times a mapping as a
   * host transfer. */
  mrb_bool raised = FALSE;
  mrb_value exc = mrb_protect_error(mrb, luma_into_buffer, &copy, &raised);
  int released = camera_v4l2_release(&cam->v4l2);
  if (raised) mrb_exc_raise(mrb, exc);
  if (released < 0) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera#read_gray: %s", cam->v4l2.error);
  }
  cam->timestamp   = camera_time_from_us(cam->v4l2.frame_ts_us);
  cam->time_source = cam->v4l2.frame_ts_driver ? CAMERA_TIME_DRIVER : CAMERA_TIME_HOST;
#endif
  return frame;
}

/* ---- cam.timestamp -> Float, or nil ----
 *
 * When the frame that the last read_gray returned was captured: seconds on
 * CLOCK_MONOTONIC for a device, start + n / fps for a recording. nil before
 * the first frame, and for a recording that was opened without fps. Like the
 * size, it is still known after close. */
static mrb_value camera_timestamp(mrb_state *mrb, mrb_value self) {
  camera *cam = camera_get(mrb, self);
  if (cam->time_source == CAMERA_TIME_NONE) return mrb_nil_value();
  return mrb_float_value(mrb, (mrb_float)cam->timestamp);
}

/* ---- cam.timestamp_source -> :driver, :host, :fps, or nil ----
 *
 * :driver  the V4L2 buffer's timestamp
 * :host    the driver's timestamp is not a time on CLOCK_MONOTONIC: the clock
 *          was read when the frame was taken from the driver, so the time is
 *          late
 * :fps     a recording: computed from the frame's number */
static mrb_value camera_timestamp_source(mrb_state *mrb, mrb_value self) {
  switch (camera_get(mrb, self)->time_source) {
  case CAMERA_TIME_DRIVER: return mrb_symbol_value(mrb_intern_lit(mrb, "driver"));
  case CAMERA_TIME_HOST:   return mrb_symbol_value(mrb_intern_lit(mrb, "host"));
  case CAMERA_TIME_FPS:    return mrb_symbol_value(mrb_intern_lit(mrb, "fps"));
  default:                 return mrb_nil_value();
  }
}

/* ---- cam.width / cam.height: the size of the frames, also after close ---- */
static mrb_value camera_width(mrb_state *mrb, mrb_value self) {
  return mrb_fixnum_value((mrb_int)camera_get(mrb, self)->width);
}

static mrb_value camera_height(mrb_state *mrb, mrb_value self) {
  return mrb_fixnum_value((mrb_int)camera_get(mrb, self)->height);
}

/* ---- cam.rewind: read a file from its first frame again ---- */
static mrb_value camera_rewind(mrb_state *mrb, mrb_value self) {
  camera *cam = camera_get_open(mrb, self);
  if (cam->kind != CAMERA_FILE) {
    mrb_raise(mrb, camera_error(mrb), "GPU::Camera#rewind: only a file can be read again");
  }
  cam->next = 0;
  return self;
}

/* ---- cam.close / cam.closed? ---- */
static mrb_value camera_close(mrb_state *mrb, mrb_value self) {
  camera_shutdown(mrb, camera_get(mrb, self));
  return mrb_nil_value();
}

static mrb_value camera_closed_p(mrb_state *mrb, mrb_value self) {
  return mrb_bool_value(camera_get(mrb, self)->kind == CAMERA_CLOSED);
}

void mrb_mruby_gpu_camera_gem_init(mrb_state *mrb) {
  gpu_rt_require(mrb, 0, 1);

  struct RClass *mod = mrb_define_module(mrb, CAMERA_MODULE_NAME);
  struct RClass *cam = mrb_define_class_under(mrb, mod, CAMERA_CLASS_NAME, mrb->object_class);
  MRB_SET_INSTANCE_TT(cam, MRB_TT_CDATA);
#ifndef CAMERA_V4L2_SIMULATED
  mrb_define_class_under(mrb, cam, "Error", mrb->eStandardError_class);
#endif

  /* A camera is made by open or open_file. */
  mrb_undef_class_method(mrb, cam, "new");
  mrb_define_class_method(mrb, cam, "open",      camera_s_open,      MRB_ARGS_REQ(3));
  mrb_define_class_method(mrb, cam, "open_file", camera_s_open_file, MRB_ARGS_ARG(3, 1) | MRB_ARGS_KEY(2, 0));
  mrb_define_class_method(mrb, cam, "v4l2?",     camera_s_v4l2_p,    MRB_ARGS_NONE());
  mrb_define_class_method(mrb, cam, "now",       camera_s_now,       MRB_ARGS_NONE());

  mrb_define_method(mrb, cam, "read_gray", camera_read_gray, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "timestamp", camera_timestamp, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "timestamp_source", camera_timestamp_source, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "width",     camera_width,     MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "height",    camera_height,    MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "rewind",    camera_rewind,    MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "close",     camera_close,     MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "closed?",   camera_closed_p,  MRB_ARGS_NONE());
}

void mrb_mruby_gpu_camera_gem_final(mrb_state *mrb) {
  (void)mrb;
}
