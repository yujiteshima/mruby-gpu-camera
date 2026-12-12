/* camera.c -- GPU::Camera: frames as GPU arrays.
 *
 *   GPU::Camera.open(device, width, height)     -> GPU::Camera   (V4L2, Linux)
 *   GPU::Camera.open_file(path, width, height)  -> GPU::Camera   (recorded YUYV)
 *   GPU::Camera.v4l2?                           -> true or false
 *   cam.read_gray  -> GPU::UInt8 of shape [height, width], or nil at the end of a file
 *   cam.width, cam.height, cam.rewind, cam.close, cam.closed?
 *
 * A frame arrives as YUYV, from the driver's mmap buffer or from a file. Its
 * luma is written straight into the mapped memory of a new runtime buffer
 * (src/yuyv_luma.h); no Ruby String is made on the way.
 */
#include <gpu_runtime.h>
#include <mruby/class.h>
#include <mruby/data.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>

#include "v4l2_capture.h"
#include "yuyv_luma.h"

/* The largest width or height accepted. It keeps width * height * 2 far from
 * overflow, and no camera is near it. */
#define CAMERA_MAX_EXTENT 16384

typedef enum camera_kind {
  CAMERA_CLOSED = 0,
  CAMERA_DEVICE,   /* a V4L2 device */
  CAMERA_FILE      /* a file of raw YUYV frames */
} camera_kind;

typedef struct camera {
  camera_kind kind;
  uint32_t    width;
  uint32_t    height;
  FILE       *fp;        /* CAMERA_FILE */
  uint8_t    *scratch;   /* CAMERA_FILE: one YUYV frame, width * height * 2 bytes */
#ifdef __linux__
  camera_v4l2 v4l2;      /* CAMERA_DEVICE */
#endif
} camera;

static void camera_shutdown(mrb_state *mrb, camera *cam) {
#ifdef __linux__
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

/* The class of a frame. mruby-gpu-narray defines it; it is looked up when a
 * frame is read, as the array contract says. */
static struct RClass *uint8_class(mrb_state *mrb) {
  struct RClass *gpu = gpu_module(mrb);
  if (!mrb_class_defined_under(mrb, gpu, "UInt8")) {
    mrb_raise(mrb, E_NAME_ERROR,
              "GPU::UInt8 is not defined: GPU::Camera needs a mruby-gpu-narray with integer dtypes");
  }
  return mrb_class_get_under(mrb, gpu, "UInt8");
}

/* A new, closed camera object. Whatever is opened into it afterwards is
 * released by the GC if a later step raises. */
static mrb_value camera_alloc(mrb_state *mrb, mrb_value klass, camera **out) {
  camera *cam = (camera *)mrb_calloc(mrb, 1, sizeof(camera));
  struct RData *data = mrb_data_object_alloc(mrb, mrb_class_ptr(klass), cam, &camera_type);
  *out = cam;
  return mrb_obj_value(data);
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

#ifdef __linux__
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

/* ---- GPU::Camera.open_file(path, width, height) ----
 *
 * The file is raw YUYV, frame after frame, with no header: what
 * `v4l2-ctl --stream-to=FILE` and `ffmpeg -f rawvideo -pix_fmt yuyv422` write.
 * So the caller gives the size. */
static mrb_value camera_s_open_file(mrb_state *mrb, mrb_value klass) {
  const char *path;
  mrb_int width, height;
  mrb_get_args(mrb, "zii", &path, &width, &height);
  check_size(mrb, width, height);

  camera *cam;
  mrb_value obj = camera_alloc(mrb, klass, &cam);
  cam->fp = fopen(path, "rb");
  if (!cam->fp) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera.open_file: %s: %s", path, strerror(errno));
  }

  long size = -1;
  if (fseek(cam->fp, 0, SEEK_END) == 0) size = ftell(cam->fp);
  if (size < 0 || fseek(cam->fp, 0, SEEK_SET) != 0) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera.open_file: %s: not a regular file", path);
  }
  size_t frame = (size_t)width * (size_t)height * 2;
  if (size == 0 || (size_t)size % frame != 0) {
    mrb_raisef(mrb, camera_error(mrb),
               "GPU::Camera.open_file: %s: %i bytes is not a whole number of %ix%i YUYV frames (%i bytes each)",
               path, (mrb_int)size, width, height, (mrb_int)frame);
  }

  cam->scratch = (uint8_t *)mrb_malloc(mrb, frame);
  cam->width   = (uint32_t)width;
  cam->height  = (uint32_t)height;
  cam->kind    = CAMERA_FILE;
  return obj;
}

/* ---- GPU::Camera.v4l2? ---- */
static mrb_value camera_s_v4l2_p(mrb_state *mrb, mrb_value klass) {
#ifdef __linux__
  return mrb_true_value();
#else
  return mrb_false_value();
#endif
}

/* ---- cam.read_gray -> GPU::UInt8 [height, width], or nil ---- */
static mrb_value camera_read_gray(mrb_state *mrb, mrb_value self) {
  camera *cam = camera_get_open(mrb, self);
  /* Before a frame is taken: both can raise. */
  struct RClass *klass = uint8_class(mrb);
  gpu_rt_context *ctx = gpu_rt_context_get(mrb);

  const uint8_t *yuyv = NULL;
  size_t stride = (size_t)cam->width * 2;

  if (cam->kind == CAMERA_FILE) {
    size_t frame = stride * cam->height;
    size_t n = fread(cam->scratch, 1, frame, cam->fp);
    if (n == 0 && feof(cam->fp)) return mrb_nil_value();
    if (n != frame) {
      mrb_raisef(mrb, camera_error(mrb), "GPU::Camera#read_gray: the file ended after %i of the %i bytes of a frame",
                 (mrb_int)n, (mrb_int)frame);
    }
    yuyv = cam->scratch;
  }
#ifdef __linux__
  else {
    if (camera_v4l2_capture(&cam->v4l2, &yuyv) < 0) {
      mrb_raisef(mrb, camera_error(mrb), "GPU::Camera#read_gray: %s", cam->v4l2.error);
    }
    stride = cam->v4l2.stride;
  }
#endif

  /* The driver's frame stays held from here to camera_v4l2_release(). If a
   * call in between raises, the next capture, or close, gives it back. */
  gpu_rt_buffer_desc desc = {
    .usage = GPU_RT_BUFFER_STORAGE,
    .dtype = GPU_RT_DTYPE_UINT8,
    .ndim  = 2,
    .shape = { cam->height, cam->width },
  };
  gpu_rt_buffer *buf = gpu_rt_buffer_create(mrb, ctx, &desc);
  mrb_value frame = gpu_rt_buffer_wrap(mrb, klass, buf);   /* the GC owns it now */

  uint8_t *luma = (uint8_t *)gpu_rt_buffer_map(mrb, buf);
  camera_yuyv_luma(yuyv, stride, luma, cam->width, cam->height);
  gpu_rt_buffer_unmap(mrb, buf);

#ifdef __linux__
  if (cam->kind == CAMERA_DEVICE) camera_v4l2_release(&cam->v4l2);
#endif
  return frame;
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
  if (fseek(cam->fp, 0, SEEK_SET) != 0) {
    mrb_raisef(mrb, camera_error(mrb), "GPU::Camera#rewind: %s", strerror(errno));
  }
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

  struct RClass *gpu = mrb_define_module(mrb, "GPU");
  struct RClass *cam = mrb_define_class_under(mrb, gpu, "Camera", mrb->object_class);
  MRB_SET_INSTANCE_TT(cam, MRB_TT_CDATA);
  mrb_define_class_under(mrb, cam, "Error", mrb->eStandardError_class);

  /* A camera is made by open or open_file. */
  mrb_undef_class_method(mrb, cam, "new");
  mrb_define_class_method(mrb, cam, "open",      camera_s_open,      MRB_ARGS_REQ(3));
  mrb_define_class_method(mrb, cam, "open_file", camera_s_open_file, MRB_ARGS_REQ(3));
  mrb_define_class_method(mrb, cam, "v4l2?",     camera_s_v4l2_p,    MRB_ARGS_NONE());

  mrb_define_method(mrb, cam, "read_gray", camera_read_gray, MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "width",     camera_width,     MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "height",    camera_height,    MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "rewind",    camera_rewind,    MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "close",     camera_close,     MRB_ARGS_NONE());
  mrb_define_method(mrb, cam, "closed?",   camera_closed_p,  MRB_ARGS_NONE());
}

void mrb_mruby_gpu_camera_gem_final(mrb_state *mrb) {
  (void)mrb;
}
