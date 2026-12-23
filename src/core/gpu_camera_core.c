/* gpu_camera_core.c -- see gpu_camera_core.h. Core C, without mruby.
 *
 * A frame arrives as YUYV, from the driver's mmap buffer or from a file. Its
 * luma is written straight into the mapped memory of a new buffer of the
 * runtime's core (yuyv_luma.h); nothing else holds the frame on the way. For
 * its colors, its rows are written into such a buffer as they are, and a
 * dispatch in the runtime's batch makes RGB of them (yuyv_rgb.h).
 *
 * test/capi builds this file a second time, into src/camera.c built with
 * CAMERA_V4L2_SIMULATED, so that GPUCameraTest::SimCamera runs this code over
 * a simulated driver and its clock. src/camera.c renames the functions for
 * that build; the code is the same.
 */

/* fileno() and fseeko(), also when the build asks for strict C99. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "gpu_camera_core.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#include "frame_time.h"
#include "v4l2_capture.h"
#include "yuyv_luma.h"
#include "yuyv_rgb.h"

/* Devices can be opened on Linux, and over the simulated driver of
 * test/capi on every system. */
#if defined(__linux__) || defined(CAMERA_V4L2_SIMULATED)
#define CAMERA_HAS_V4L2 1
#endif

#ifdef CAMERA_V4L2_SIMULATED
/* Set by test/camera_test.rb (test/capi/src/sim_driver.c): to make the next
 * mapping of a frame's buffer fail, to make the next conversion to RGB fail,
 * and to have at most this many workgroups in a row of that dispatch (0: as
 * many as the device allows). */
extern int sim_fail_next_copy;
extern int sim_fail_next_dispatch;
extern int sim_max_groups;
#endif

typedef enum camera_kind {
  CAMERA_CLOSED = 0,
  CAMERA_DEVICE,   /* a V4L2 device */
  CAMERA_FILE,     /* a file of raw YUYV frames */
  CAMERA_RELEASED = 0x7e1ea5ed   /* released and kept, under the stress switch only (see below) */
} camera_kind;

struct gpu_camera {
  camera_kind kind;
  uint32_t    width;
  uint32_t    height;
  FILE       *fp;        /* CAMERA_FILE */
  uint8_t    *scratch;   /* CAMERA_FILE: one YUYV frame, stride * height bytes */
  size_t      stride;    /* CAMERA_FILE: bytes from one row to the next */
  size_t      frames;    /* CAMERA_FILE: how many the file holds */
  size_t      next;      /* CAMERA_FILE: the frame the next read returns */
  camera_timeline timeline;   /* CAMERA_FILE: the times of its frames, if it was given a frame rate */
  double      timestamp;      /* when the last frame returned was captured, in seconds */
  long        time_source;    /* where `timestamp` comes from: a gpu_cam_time_source */
#ifdef CAMERA_HAS_V4L2
  camera_v4l2 v4l2;      /* CAMERA_DEVICE */
#endif
};

long gpu_cam_api_version(void) {
  return GPU_CAM_API_VERSION;
}

long gpu_cam_check_core(void) {
  const long have = gpu_core_api_version();
  const long major = have >> 16, minor = have & 0xffff;
  const int ok = major == GPU_CORE_API_VERSION_MAJOR &&
                 (major == 0 ? minor == GPU_CORE_API_VERSION_MINOR
                             : minor >= GPU_CORE_API_VERSION_MINOR);
  if (ok) return 0;
  const int runtime_is_older = GPU_CORE_API_VERSION_MAJOR > major ||
    (GPU_CORE_API_VERSION_MAJOR == major && GPU_CORE_API_VERSION_MINOR > minor);
  return gpu_core_fail(GPU_CORE_RUNTIME,
    "mruby-gpu-camera was built with the core API %d.%d of mruby-gpu-runtime "
    "(its copy of gpu_core.h), but the runtime provides %ld.%ld. %s",
    GPU_CORE_API_VERSION_MAJOR, GPU_CORE_API_VERSION_MINOR, major, minor,
    runtime_is_older ? "Update mruby-gpu-runtime."
                     : "Update mruby-gpu-camera, or build with an older mruby-gpu-runtime.");
}

void gpu_cam_shutdown(void) {
  camera_rgb_release();
}

long gpu_cam_has_v4l2(void) {
#ifdef CAMERA_HAS_V4L2
  return 1;
#else
  return 0;
#endif
}

double gpu_cam_now(void) {
  double seconds;
  char why[CAMERA_TIME_ERROR_SIZE];
  if (camera_time_now(&seconds, why, sizeof(why)) < 0) {
    gpu_core_fail(GPU_CORE_CAMERA, "GPU::Camera.now: %s", why);
    return (double)NAN;
  }
  return seconds;
}

/* ---- Opening ---- */

long gpu_cam_check_size(int64_t width, int64_t height) {
  if (width < 2 || height < 1 || width > GPU_CAM_MAX_EXTENT || height > GPU_CAM_MAX_EXTENT) {
    return gpu_core_fail(GPU_CORE_ARGUMENT,
                         "a frame of %lldx%lld: the width must be 2..%d and the height 1..%d",
                         (long long)width, (long long)height, GPU_CAM_MAX_EXTENT, GPU_CAM_MAX_EXTENT);
  }
  if (width % 2 != 0) {
    return gpu_core_fail(GPU_CORE_ARGUMENT, "a frame of %lldx%lld: YUYV needs an even width",
                         (long long)width, (long long)height);
  }
  return 0;
}

long gpu_cam_check_frame(int64_t width, int64_t height, int64_t stride) {
  if (gpu_cam_check_size(width, height) != 0) return -1;
  if (stride < width * 2 || stride > GPU_CAM_MAX_EXTENT * 4) {
    return gpu_core_fail(GPU_CORE_ARGUMENT, "a stride of %lld bytes: a row of %lld pixels needs %lld..%d",
                         (long long)stride, (long long)width, (long long)(width * 2),
                         GPU_CAM_MAX_EXTENT * 4);
  }
  return 0;
}

long gpu_cam_check_times(long fps_given, long start_given) {
  if (start_given && !fps_given) {
    return gpu_core_fail(GPU_CORE_ARGUMENT,
                         "GPU::Camera.open_file: start: is the time of the first frame, "
                         "and needs fps: for the frames after it");
  }
  return 0;
}

/* The times of a recording with `fps` frames a second from `start`, into
 * `timeline`. 0, or -1 with GPU_CORE_ARGUMENT. */
static long timeline_set(camera_timeline *timeline, double fps, double start) {
  char why[CAMERA_TIME_ERROR_SIZE];
  if (camera_timeline_set(timeline, fps, start, why, sizeof(why)) < 0) {
    return gpu_core_fail(GPU_CORE_ARGUMENT, "GPU::Camera.open_file: %s", why);
  }
  return 0;
}

long gpu_cam_check_timeline(double fps, double start) {
  camera_timeline timeline = { 0, 0.0, 0.0 };
  return timeline_set(&timeline, fps, start);
}

long gpu_cam_check_device(const char *device, int64_t width, int64_t height) {
  if (!device) return gpu_core_fail(GPU_CORE_ARGUMENT, "GPU::Camera.open: no device");
  if (gpu_cam_check_size(width, height) != 0) return -1;
#ifndef CAMERA_HAS_V4L2
  return gpu_core_fail(GPU_CORE_CAMERA,
                       "GPU::Camera.open: %s: devices are read through V4L2, which this system does not have; "
                       "GPU::Camera.open_file reads recorded frames", device);
#else
  return 0;
#endif
}

/* Close the device or the file, and free the frame of a file. A camera that
 * was released and kept stays as it is. */
static void camera_shutdown(gpu_camera *cam) {
  if (cam->kind == CAMERA_RELEASED) return;
#ifdef CAMERA_HAS_V4L2
  /* Only a device: the struct of a file is zero, and its fd 0 is not ours. */
  if (cam->kind == CAMERA_DEVICE) camera_v4l2_close(&cam->v4l2);
#endif
  if (cam->fp) fclose(cam->fp);
  cam->fp = NULL;
  free(cam->scratch);
  cam->scratch = NULL;
  cam->kind = CAMERA_CLOSED;
}

static gpu_camera *new_camera(const char *fn) {
  gpu_camera *cam = (gpu_camera *)calloc(1, sizeof(gpu_camera));
  if (!cam) gpu_core_fail(GPU_CORE_NO_MEMORY, "%s: no memory for a camera", fn);
  return cam;
}

gpu_camera *gpu_cam_open(const char *device, int64_t width, int64_t height) {
  if (gpu_cam_check_device(device, width, height) != 0) return NULL;

#ifdef CAMERA_HAS_V4L2
  gpu_camera *cam = new_camera("GPU::Camera.open");
  if (!cam) return NULL;
  if (camera_v4l2_open(&cam->v4l2, device, (uint32_t)width, (uint32_t)height) < 0) {
    /* camera_v4l2_open() has closed everything. */
    gpu_core_fail(GPU_CORE_CAMERA, "GPU::Camera.open: %s: %s", device, cam->v4l2.error);
    free(cam);
    return NULL;
  }
  cam->kind   = CAMERA_DEVICE;
  cam->width  = cam->v4l2.width;    /* the driver's choice, which may differ */
  cam->height = cam->v4l2.height;
  return cam;
#else
  return NULL;   /* not reached: gpu_cam_check_device() refused it */
#endif
}

/* Fail for a file that cannot be read as frames, with everything closed
 * first, so that a program that tries many files does not run out of
 * descriptors. */
static gpu_camera *open_file_failed(gpu_camera *cam, const char *path, const char *reason) {
  camera_shutdown(cam);
  free(cam);
  gpu_core_fail(GPU_CORE_CAMERA, "GPU::Camera.open_file: %s: %s", path, reason);
  return NULL;
}

gpu_camera *gpu_cam_open_file(const char *path, int64_t width, int64_t height, int64_t stride,
                              long timed, double fps, double start) {
  if (!path) {
    gpu_core_fail(GPU_CORE_ARGUMENT, "GPU::Camera.open_file: no path");
    return NULL;
  }
  if (gpu_cam_check_frame(width, height, stride) != 0) return NULL;

  /* The times, before anything is opened. */
  camera_timeline timeline = { 0, 0.0, 0.0 };
  if (timed && timeline_set(&timeline, fps, start) != 0) return NULL;

  gpu_camera *cam = new_camera("GPU::Camera.open_file");
  if (!cam) return NULL;
  cam->fp = fopen(path, "rb");
  if (!cam->fp) {
    int err = errno;
    return open_file_failed(cam, path, strerror(err));
  }

  struct stat st;
  if (fstat(fileno(cam->fp), &st) != 0) {
    int err = errno;
    return open_file_failed(cam, path, strerror(err));
  }
  if (!S_ISREG(st.st_mode)) return open_file_failed(cam, path, "not a regular file");

  size_t frame = (size_t)stride * (size_t)height;
  if (st.st_size == 0 || (size_t)st.st_size % frame != 0) {
    camera_shutdown(cam);
    free(cam);
    gpu_core_fail(GPU_CORE_CAMERA,
                  "GPU::Camera.open_file: %s: %lld bytes is not a whole number of %lldx%lld YUYV frames (%lld bytes each)",
                  path, (long long)st.st_size, (long long)width, (long long)height, (long long)frame);
    return NULL;
  }

  char why[CAMERA_TIME_ERROR_SIZE];
  if (camera_timeline_check(&timeline, (uint64_t)((size_t)st.st_size / frame), why, sizeof(why)) < 0) {
    camera_shutdown(cam);
    free(cam);
    gpu_core_fail(GPU_CORE_ARGUMENT, "GPU::Camera.open_file: %s: %s", path, why);
    return NULL;
  }

  cam->scratch = (uint8_t *)malloc(frame);
  if (!cam->scratch) {
    camera_shutdown(cam);
    free(cam);
    gpu_core_fail(GPU_CORE_NO_MEMORY, "GPU::Camera.open_file: no memory for a frame of %lld bytes",
                  (long long)frame);
    return NULL;
  }
  cam->width    = (uint32_t)width;
  cam->height   = (uint32_t)height;
  cam->stride   = (size_t)stride;
  cam->frames   = (size_t)st.st_size / frame;
  cam->next     = 0;
  cam->timeline = timeline;
  cam->kind     = CAMERA_FILE;
  return cam;
}

/* ---- Reading ---- */

long gpu_cam_check_open(const gpu_camera *cam) {
  if (cam->kind == CAMERA_FILE || cam->kind == CAMERA_DEVICE) return 0;
  if (cam->kind == CAMERA_RELEASED) {
    return gpu_core_fail(GPU_CORE_CAMERA, "the camera was used after it was released");
  }
  return gpu_core_fail(GPU_CORE_CAMERA, "the camera is closed");
}

long gpu_cam_at_end(const gpu_camera *cam) {
  return cam->kind == CAMERA_FILE && cam->next >= cam->frames;
}

/* Read frame `next` of a file into the scratch frame. It is read at its own
 * offset, and `next` moves only when the frame is returned, so a failure
 * after this does not use the frame up. `fn` is the Ruby method, for the
 * messages. 0 or -1. */
static long read_file_frame(gpu_camera *cam, const char *fn) {
  size_t frame = cam->stride * cam->height;
  errno = 0;
  size_t n = 0;
  if (fseeko(cam->fp, (off_t)(cam->next * frame), SEEK_SET) == 0) {
    n = fread(cam->scratch, 1, frame, cam->fp);
  }
  if (n == frame) return 0;
  int err = errno;
  if (ferror(cam->fp) || err != 0) {
    clearerr(cam->fp);
    return gpu_core_fail(GPU_CORE_CAMERA, "%s: reading frame %lld: %s",
                         fn, (long long)cam->next, strerror(err ? err : EIO));
  }
  return gpu_core_fail(GPU_CORE_CAMERA,
                       "%s: the file ended after %lld of the %lld bytes of frame %lld; "
                       "it was %lld frames long when it was opened",
                       fn, (long long)n, (long long)frame, (long long)cam->next, (long long)cam->frames);
}

/* What every read does first. 0 when there is a frame to return: the camera
 * is open, the runtime's core has started, and the frame of a file is in the
 * scratch frame. -1 otherwise, without a failure at the end of a file. */
static long read_begin(gpu_camera *cam, const char *fn) {
  if (gpu_cam_check_open(cam) != 0) return -1;
  if (gpu_cam_at_end(cam)) return -1;   /* the end of the file, which is no failure */
  if (gpu_core_start() != 0) return -1;
  return cam->kind == CAMERA_FILE ? read_file_frame(cam, fn) : 0;
}

/* How a YUYV frame goes into the mapped memory of a buffer:
 * camera_yuyv_luma() or camera_yuyv_rows(). */
typedef void (*frame_copy)(const uint8_t *src, size_t stride, uint8_t *dst, size_t width, size_t height);

/* Map the buffer, write a YUYV frame into it, unmap. 0, or -1 when the
 * mapping fails. */
static long copy_into(gpu_core_buffer *buf, frame_copy copy, const uint8_t *yuyv, size_t stride,
                      uint32_t width, uint32_t height) {
#ifdef CAMERA_V4L2_SIMULATED
  if (sim_fail_next_copy) {
    sim_fail_next_copy = 0;
    return gpu_core_fail(GPU_CORE_OUT_OF_MEMORY, "simulated: the buffer could not be mapped");
  }
#endif
  uint8_t *dst = (uint8_t *)gpu_core_buffer_map(buf);
  if (!dst) return -1;
  copy(yuyv, stride, dst, width, height);
  gpu_core_buffer_unmap(buf);
  return 0;
}

/* Write the frame that read_begin() found into `buf`: a file's from the
 * scratch frame, a device's from the driver. The buffers are made before
 * this, so that a failure to make one holds no frame of a device. 0, or -1
 * with every buffer of a device back in the driver. */
static long frame_into(gpu_camera *cam, const char *fn, gpu_core_buffer *buf, frame_copy copy) {
  if (cam->kind == CAMERA_FILE) {
    return copy_into(buf, copy, cam->scratch, cam->stride, cam->width, cam->height);
  }

  /* Neither a file nor a device: a camera that the collection inside
   * gpu_core_buffer_create() released, because its binding did not hold it
   * (see "The cameras that the stress switch keeps"). This records why:
   * closed, or released. */
  if (cam->kind != CAMERA_DEVICE) return gpu_cam_check_open(cam);

#ifdef CAMERA_HAS_V4L2
  const uint8_t *yuyv;
  if (camera_v4l2_capture(&cam->v4l2, &yuyv) < 0) {
    return gpu_core_fail(GPU_CORE_CAMERA, "%s: %s", fn, cam->v4l2.error);
  }

  /* The driver's frame is held from here, and goes back whether the copy
   * fails or not: a frame left held would take a buffer from the driver, and
   * the next read would return an old frame from the remaining ones. The
   * buffer is not mapped while waiting for the frame, because GPU.profile
   * times a mapping as a host transfer. A failed copy has recorded its
   * failure, which the release does not touch. */
  const long copied   = copy_into(buf, copy, yuyv, cam->v4l2.stride, cam->width, cam->height);
  const int  released = camera_v4l2_release(&cam->v4l2);
  if (copied != 0) return -1;
  if (released < 0) return gpu_core_fail(GPU_CORE_CAMERA, "%s: %s", fn, cam->v4l2.error);
  return 0;
#else
  /* Not reached: without V4L2 no camera is a device. */
  return gpu_core_fail(GPU_CORE_CAMERA, "%s: not a file", fn);
#endif
}

/* The frame of frame_into() is returned, and nothing can fail any more: its
 * time becomes the camera's, and a file goes on to its next frame. */
static void read_end(gpu_camera *cam) {
  if (cam->kind == CAMERA_FILE) {
    if (cam->timeline.timed) {
      cam->timestamp   = camera_timeline_at(&cam->timeline, (uint64_t)cam->next);
      cam->time_source = GPU_CAM_TIME_FPS;
    }
    cam->next++;
    return;
  }
#ifdef CAMERA_HAS_V4L2
  cam->timestamp   = camera_time_from_us(cam->v4l2.frame_ts_us);
  cam->time_source = cam->v4l2.frame_ts_driver ? GPU_CAM_TIME_DRIVER : GPU_CAM_TIME_HOST;
#endif
}

gpu_core_buffer *gpu_cam_read_gray(gpu_camera *cam) {
  static const char fn[] = "GPU::Camera#read_gray";
  if (read_begin(cam, fn) != 0) return NULL;

  gpu_core_buffer *luma = gpu_core_buffer_create(0, GPU_CORE_BUFFER_STORAGE, GPU_CORE_DTYPE_UINT8, 2,
                                                 cam->height, cam->width, 0, 0);
  if (!luma) return NULL;
  if (frame_into(cam, fn, luma, camera_yuyv_luma) != 0) {
    gpu_core_buffer_release(luma);
    return NULL;
  }
  read_end(cam);
  return luma;
}

/* Record the conversion of the frame's rows, in `range`, to RGB. 0 or -1. */
static long convert_to_rgb(const gpu_camera *cam, gpu_core_buffer *yuyv, gpu_core_buffer *rgb, long range) {
  int64_t max_groups = gpu_core_max_workgroups();
#ifdef CAMERA_V4L2_SIMULATED
  if (sim_fail_next_dispatch) {
    sim_fail_next_dispatch = 0;
    return gpu_core_fail(GPU_CORE_ERROR, "simulated: the dispatch could not be recorded");
  }
  if (sim_max_groups > 0) max_groups = sim_max_groups;
#endif
  return camera_rgb_dispatch(yuyv, rgb, cam->width, cam->height, range == GPU_CAM_RANGE_LIMITED, max_groups);
}

gpu_core_buffer *gpu_cam_read_rgb_range(gpu_camera *cam, long range) {
  static const char fn[] = "GPU::Camera#read_rgb";
  if (range != GPU_CAM_RANGE_FULL && range != GPU_CAM_RANGE_LIMITED) {
    gpu_core_fail(GPU_CORE_ARGUMENT, "%s: a color range of %ld: it must be %d (full) or %d (limited)",
                  fn, range, GPU_CAM_RANGE_FULL, GPU_CAM_RANGE_LIMITED);
    return NULL;
  }
  if (read_begin(cam, fn) != 0) return NULL;
  if (camera_rgb_prepare() != 0) return NULL;

  /* The rows go into a new buffer for every frame, and not into one that is
   * kept: an earlier frame may still wait in the batch, and writing over its
   * rows would have to run the batch first. The runtime's pool makes a new
   * buffer cheap. */
  gpu_core_buffer *yuyv = gpu_core_buffer_create(0, GPU_CORE_BUFFER_STORAGE, GPU_CORE_DTYPE_UINT8, 2,
                                                 cam->height, cam->width * 2, 0, 0);
  if (!yuyv) return NULL;
  gpu_core_buffer *rgb = gpu_core_buffer_create(0, GPU_CORE_BUFFER_STORAGE, GPU_CORE_DTYPE_UINT8, 3,
                                                cam->height, cam->width, 3, 0);
  if (rgb) {
    if (frame_into(cam, fn, yuyv, camera_yuyv_rows) == 0 && convert_to_rgb(cam, yuyv, rgb, range) == 0) {
      read_end(cam);
    } else {
      gpu_core_buffer_release(rgb);
      rgb = NULL;
    }
  }
  gpu_core_buffer_release(yuyv);   /* the batch keeps it until the dispatch has run */
  return rgb;
}

gpu_core_buffer *gpu_cam_read_rgb(gpu_camera *cam) {
  return gpu_cam_read_rgb_range(cam, GPU_CAM_RANGE_FULL);
}

long gpu_cam_rewind(gpu_camera *cam) {
  if (gpu_cam_check_open(cam) != 0) return -1;
  if (cam->kind != CAMERA_FILE) {
    return gpu_core_fail(GPU_CORE_CAMERA, "GPU::Camera#rewind: only a file can be read again");
  }
  cam->next = 0;
  return 0;
}

/* ---- What a camera knows ---- */

int64_t gpu_cam_width(const gpu_camera *cam) {
  return (int64_t)cam->width;
}

int64_t gpu_cam_height(const gpu_camera *cam) {
  return (int64_t)cam->height;
}

long gpu_cam_timestamp_source(const gpu_camera *cam) {
  return cam->time_source;
}

double gpu_cam_timestamp(const gpu_camera *cam) {
  if (cam->time_source == GPU_CAM_TIME_NONE) return (double)NAN;
  return cam->timestamp;
}

/* ---- Closing ---- */

void gpu_cam_close(gpu_camera *cam) {
  camera_shutdown(cam);
}

long gpu_cam_closed(const gpu_camera *cam) {
  return cam->kind == CAMERA_CLOSED || cam->kind == CAMERA_RELEASED;
}

/* ---- The cameras that the stress switch keeps ----
 *
 * A binding holds the object of a camera while the core uses its handle
 * (gpu_camera_core.h): the collection that gpu_core_buffer_create() may run
 * inside a read must not release that camera. The runtime's stress switch
 * (GPU_CORE_GC_STRESS, gpu_core.h) runs that collection before every buffer,
 * so a binding that breaks the rule has its camera released there every time.
 * While the switch is on, gpu_cam_release() closes the camera, marks it
 * CAMERA_RELEASED and keeps it, as the runtime keeps the structs of the
 * buffers it frees: a handle used after its release is then refused by
 * gpu_cam_check_open() and by the reads, instead of reading memory that
 * malloc may have given to something else. The cost is the struct of every
 * camera released while the switch is on. They are freed by the first release
 * after the runtime has shut down; those still kept at exit are held here. */
static gpu_camera **kept_cameras;
static size_t kept_len, kept_cap;

static int stress_switch_on(void) {
  return gpu_core_ready() && gpu_core_memory(GPU_CORE_MEMORY_GC_STRESS) == 1;
}

static void kept_cameras_free(void) {
  for (size_t i = 0; i < kept_len; i++) free(kept_cameras[i]);
  free(kept_cameras);
  kept_cameras = NULL;
  kept_len = kept_cap = 0;
}

void gpu_cam_release(gpu_camera *cam) {
  if (!cam) return;
  if (cam->kind == CAMERA_RELEASED) return;   /* kept already: a second release */
  camera_shutdown(cam);
  if (stress_switch_on()) {
    if (kept_len == kept_cap) {
      size_t cap = kept_cap ? kept_cap * 2 : 64;
      gpu_camera **k = (gpu_camera **)realloc(kept_cameras, cap * sizeof(*k));
      if (k) {
        kept_cameras = k;
        kept_cap = cap;
      }
    }
    if (kept_len < kept_cap) {
      cam->kind = CAMERA_RELEASED;
      kept_cameras[kept_len++] = cam;
      return;
    }
    /* No host memory to keep it: freed as without the switch. */
  } else if (kept_len > 0) {
    kept_cameras_free();   /* the runtime has shut down */
  }
  free(cam);
}
