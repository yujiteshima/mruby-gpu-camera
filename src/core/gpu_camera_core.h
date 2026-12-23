/* gpu_camera_core.h -- the core of mruby-gpu-camera: the frames of a V4L2
 * device or of a file of raw YUYV, as uint8 buffers of the runtime's core,
 * in plain C.
 *
 * Both forms of the camera are built on it (mruby-gpu-runtime's
 * docs/spinel.md, section 6): the binding for mruby (src/camera.c) and the
 * binding for Spinel. The core includes no mruby header and no Spinel header,
 * and it never raises. It follows the conventions of the runtime's
 * gpu_core.h:
 *
 *  - A camera is a gpu_camera handle. gpu_cam_open() and
 *    gpu_cam_open_file() make one, and gpu_cam_release() frees it.
 *    gpu_cam_close() stops it reading and keeps the handle, so its size and
 *    its last timestamp can still be read.
 *  - A frame is a new buffer of the runtime's core: uint8, [height, width]
 *    for its luma or [height, width, 3] for its colors, usable as a storage
 *    buffer. The caller owns it (gpu_core_buffer_release()).
 *  - A function that makes something returns it, or NULL. A function that
 *    does something else returns 0, or -1; gpu_cam_now() and
 *    gpu_cam_timestamp(), which return a time, return NaN instead. The
 *    reason for a failure is in the runtime's last-error record
 *    (gpu_core_last_error_kind(), _message()), and the binding raises what
 *    it stands for: GPU_CORE_CAMERA is GPU::Camera::Error. The messages are
 *    the ones mruby-gpu-camera has always raised, so they name the Ruby
 *    method a mistake was made in.
 *  - Arguments and results are integers, doubles, C strings and handles, so
 *    that Spinel's ffi_func can call every function here. Sizes are int64_t,
 *    as in gpu_core.h; kinds, statuses and flags are long.
 *  - Host memory comes from malloc. Running out of it is GPU_CORE_NO_MEMORY,
 *    which the binding for mruby raises as NoMemoryError, as mrb_malloc did.
 *  - The reads, gpu_cam_read_gray(), gpu_cam_read_rgb() and
 *    gpu_cam_read_rgb_range(), create buffers, so the runtime's collect hook
 *    may run inside them. A binding keeps the object that holds the camera
 *    handle in a local variable, in `self` or in an argument until the call
 *    returns. Under the runtime's stress switch, a binding that breaks this
 *    rule has its camera refused every time (gpu_cam_release()).
 *  - The reads in color keep their pipeline, one for both ranges, for the next
 *    call, and gpu_cam_shutdown() gives it back.
 *  - Everything runs on one thread.
 *
 * What a binding does on its own: reading Ruby values (an Integer from a
 * Float, the keywords fps:, start: and range:), wrapping a frame in
 * GPU::UInt8 (a class of mruby-gpu-narray), nil at the end of a file, and the
 * Symbols of range: and timestamp_source.
 *
 * This file includes "gpu_core.h", a copy of the runtime's src/core/gpu_core.h
 * kept next to it, because spin gives a package's C no path to another
 * package's headers. CI fails when the copy differs from the runtime's, and
 * gpu_cam_check_core() fails when the runtime it runs with has another API.
 */
#ifndef GPU_CAMERA_CORE_H
#define GPU_CAMERA_CORE_H

#include <stddef.h>
#include <stdint.h>
#include "gpu_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---- API version ----
 *
 * The version of this header. The rules are those of GPU_CORE_API_VERSION. */
#define GPU_CAM_API_VERSION_MAJOR 0
#define GPU_CAM_API_VERSION_MINOR 3   /* 0.3: gpu_cam_read_rgb_range() */
#define GPU_CAM_API_VERSION ((GPU_CAM_API_VERSION_MAJOR << 16) | GPU_CAM_API_VERSION_MINOR)

long gpu_cam_api_version(void);

/* Check that the runtime's core is the API version of the copy of gpu_core.h
 * that this core was compiled with: the same major number, and while it is
 * 0 the same minor number. 0, or -1 (GPU_CORE_RUNTIME) with a message that
 * names both versions. Needs no device. A binding calls it once, when it
 * loads. */
long gpu_cam_check_core(void);

/* Give back what the core holds on the device: the pipeline of the reads in
 * color. Call it before the runtime's core shuts the device down. The next
 * read that needs the pipeline makes it again. The cameras stay as they
 * are. */
void gpu_cam_shutdown(void);

/* ---- The system ---- */

/* 1 when devices can be opened: this core was built with V4L2 (Linux).
 * Elsewhere 0, and only recorded frames can be read. */
long gpu_cam_has_v4l2(void);

/* CLOCK_MONOTONIC in seconds: the clock of a device's timestamps. NaN, with
 * GPU_CORE_CAMERA, when the clock cannot be read. */
double gpu_cam_now(void);

/* ---- Opening ---- */

/* The largest width or height. It keeps width * height * 2 far from
 * overflow, and no camera is near it. */
#define GPU_CAM_MAX_EXTENT 16384

/* The checks of the arguments of the open functions, for a binding that
 * reads other arguments between them, or that makes the object for a camera
 * before the core opens one. GPU::Camera.open_file has always checked the
 * size, the stride, and that start: comes with fps:, before it converts fps:
 * and start: to Floats; and GPU::Camera has always refused what these refuse
 * before it made an object. 0, or -1 with the failure that the open function
 * would report. The open functions make the same checks again.
 *
 * gpu_cam_check_size: YUYV frames of width x height, the width even, 2 to
 *   GPU_CAM_MAX_EXTENT, the height 1 to GPU_CAM_MAX_EXTENT. GPU_CORE_ARGUMENT.
 * gpu_cam_check_frame: the same, then the stride of a recording: the bytes
 *   from one row to the next, 2 * width to 4 * GPU_CAM_MAX_EXTENT.
 *   GPU_CORE_ARGUMENT.
 * gpu_cam_check_times: a time for the first frame (start_given not 0) needs
 *   a frame rate (fps_given not 0) for the frames after it.
 *   GPU_CORE_ARGUMENT.
 * gpu_cam_check_timeline: the frame rate and the time of the first frame of
 *   a timed recording, within the limits of frame_time.h. GPU_CORE_ARGUMENT.
 * gpu_cam_check_device: what gpu_cam_open() refuses before it opens anything:
 *   no device (GPU_CORE_ARGUMENT), the size (gpu_cam_check_size()), and a
 *   system without V4L2 (GPU_CORE_CAMERA). */
long gpu_cam_check_size(int64_t width, int64_t height);
long gpu_cam_check_frame(int64_t width, int64_t height, int64_t stride);
long gpu_cam_check_times(long fps_given, long start_given);
long gpu_cam_check_timeline(double fps, double start);
long gpu_cam_check_device(const char *device, int64_t width, int64_t height);

typedef struct gpu_camera gpu_camera;

/* Open the V4L2 device `device` (such as "/dev/video0"), ask it for YUYV
 * frames of width x height, and start streaming. The driver may choose
 * another size: gpu_cam_width() and gpu_cam_height() say which.
 *
 * NULL on failure: what gpu_cam_check_device() refuses (GPU_CORE_CAMERA
 * always on a system without V4L2, gpu_cam_has_v4l2()), and
 * GPU_CORE_CAMERA when the device cannot be opened or used. */
gpu_camera *gpu_cam_open(const char *device, int64_t width, int64_t height);

/* Open the file `path` of raw YUYV frames of width x height, frame after
 * frame with no header: what `v4l2-ctl --stream-to=FILE` and
 * `ffmpeg -f rawvideo -pix_fmt yuyv422` write. A row starts every `stride`
 * bytes: 2 * width, or more for a recording from a device that pads its
 * rows.
 *
 * A recording carries no times. When `timed` is not 0, frame n has the
 * timestamp start + n / fps, and `fps` and `start` must be within the
 * limits of frame_time.h (gpu_cam_check_timeline()); when it is 0, the
 * frames have none, and `fps` and `start` are not read.
 *
 * NULL on failure, with everything closed again: GPU_CORE_ARGUMENT for a
 * size or a stride gpu_cam_check_frame() refuses, for times
 * gpu_cam_check_timeline() refuses, and for a recording whose last frame
 * would be past the largest time; GPU_CORE_CAMERA for a file that cannot be
 * opened, that is not a regular file, or whose length is not a whole number
 * of frames. */
gpu_camera *gpu_cam_open_file(const char *path, int64_t width, int64_t height, int64_t stride,
                              long timed, double fps, double start);

/* ---- Reading ---- */

/* 0 when the camera is open, else -1 with GPU_CORE_CAMERA: "the camera is
 * closed", or "the camera was used after it was released" for a handle that
 * the stress switch kept (gpu_cam_release()). The check that the reads and
 * gpu_cam_rewind() make first, for a binding that checks something of its own
 * before it calls one of them. */
long gpu_cam_check_open(const gpu_camera *cam);

/* The next frame's luma, in a new uint8 buffer of [height, width]. Starts
 * the runtime's core (gpu_core_start()) when it has not started.
 *
 * From a file, frames come in order, and gpu_cam_rewind() starts again. From
 * a device, the frame is the newest one, if it is fresh, or else the next
 * one (v4l2_capture.h).
 *
 * NULL, without a failure, after the last frame of a file:
 * gpu_cam_at_end() is 1 then, and was 1 before the call. Otherwise NULL is a
 * failure: GPU_CORE_CAMERA when the camera is closed or the frame cannot be
 * read, or a kind of the runtime's when the buffer cannot be made or mapped.
 * A failure leaves the camera as it was: a file stays at the same frame, a
 * device has every buffer back, and the timestamp is still that of the last
 * frame returned. */
gpu_core_buffer *gpu_cam_read_gray(gpu_camera *cam);

/* The range of a frame's Y, U and V: which bytes stand for black, white and
 * the strongest colors. The caller says which it is: a recording does not, and
 * the core does not ask the driver. */
enum gpu_cam_color_range {
  GPU_CAM_RANGE_FULL = 0,      /* Y is 0 for black and 255 for white */
  GPU_CAM_RANGE_LIMITED = 1    /* Y is 16 for black and 235 for white, and U and V are 16 to 240 */
};

/* The next frame's colors, in a new uint8 buffer of [height, width, 3]: the
 * red, green and blue of each pixel, by BT.601 in `range`, a
 * gpu_cam_color_range (the formulas are in README.md, "Color", and in
 * shader/yuyv_to_rgb.comp). Everything else is as in gpu_cam_read_gray():
 * which frame it is, its timestamp, the end of a file, and what a failure
 * leaves behind. Each read takes a frame of its own: one in gray and one in
 * color give two different frames, not two forms of one.
 *
 * Any other `range` is GPU_CORE_ARGUMENT, before anything is read: it uses no
 * frame up. At the end of a file gpu_cam_at_end() is 1 then as well, so a
 * binding that tells the end by it passes only these two.
 *
 * The GPU does the conversion, and this function does not wait for it. The
 * dispatch is recorded in the runtime's batch, labelled "yuyv_to_rgb", and
 * runs when a result is needed (gpu_core_dispatch()). The frame itself has
 * been copied when this returns: a device has its buffer back. */
gpu_core_buffer *gpu_cam_read_rgb_range(gpu_camera *cam, long range);

/* gpu_cam_read_rgb_range() of GPU_CAM_RANGE_FULL. */
gpu_core_buffer *gpu_cam_read_rgb(gpu_camera *cam);

/* 1 when the camera is an open file whose frames have all been read, so
 * that a read returns NULL without a failure; else 0. */
long gpu_cam_at_end(const gpu_camera *cam);

/* Read the file from its first frame again. 0, or -1 with GPU_CORE_CAMERA
 * when the camera is closed or is a device. The timestamp does not change. */
long gpu_cam_rewind(gpu_camera *cam);

/* ---- What a camera knows, open or closed ---- */

/* The size of the frames: the caller's for a file, the driver's choice for
 * a device. */
int64_t gpu_cam_width(const gpu_camera *cam);
int64_t gpu_cam_height(const gpu_camera *cam);

/* Where the timestamp of the last frame returned comes from. */
enum gpu_cam_time_source {
  GPU_CAM_TIME_NONE = 0,   /* no frame has been returned, or the frames have no times */
  GPU_CAM_TIME_DRIVER,     /* the timestamp of the V4L2 buffer */
  GPU_CAM_TIME_HOST,       /* the driver's timestamp is not a time on CLOCK_MONOTONIC: the clock,
                            * read when the frame was taken from the driver, so the time is late */
  GPU_CAM_TIME_FPS         /* a recording: start + n / fps */
};

long gpu_cam_timestamp_source(const gpu_camera *cam);

/* When the last frame returned, by any read, was captured: seconds on
 * CLOCK_MONOTONIC for a device, start + n / fps for a recording. NaN while
 * the source is GPU_CAM_TIME_NONE. */
double gpu_cam_timestamp(const gpu_camera *cam);

/* ---- Closing ---- */

/* Stop reading: close the device or the file. The handle stays valid, and
 * what it knows can still be read. Safe to call twice. */
void gpu_cam_close(gpu_camera *cam);

/* 1 after gpu_cam_close(), and for a handle that the stress switch kept;
 * else 0. */
long gpu_cam_closed(const gpu_camera *cam);

/* Close the camera and free the handle. NULL is ignored.
 *
 * While the runtime's stress switch is on (gpu_core_memory() of
 * GPU_CORE_MEMORY_GC_STRESS, in a started core), the handle is closed and
 * kept instead, marked as released, as the runtime keeps the buffers it
 * frees: a binding that uses it after this gets "the camera was used after
 * it was released" from gpu_cam_check_open() and from the reads, never memory
 * that was freed, and a second release of it is ignored. What is kept is
 * freed by the first release after gpu_core_shutdown(). */
void gpu_cam_release(gpu_camera *cam);

#ifdef __cplusplus
}
#endif

#endif
