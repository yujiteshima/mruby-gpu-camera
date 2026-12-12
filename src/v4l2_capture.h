/* v4l2_capture.h -- YUYV frames from a V4L2 device, through mmap buffers.
 *
 * Linux only: v4l2_capture.c is empty elsewhere, and camera.c does not call
 * these functions there. Nothing here knows about mruby or the GPU.
 *
 * Moved from mruby-gpu (src/v4l2_capture.c). What changed: the dequeued
 * buffer is remembered per camera and not in a global, a failure is described
 * in `error` and not printed, the device must really give YUYV, rows may be
 * padded (`stride`), and a capture returns the newest frame.
 */
#ifndef MRUBY_GPU_CAMERA_V4L2_CAPTURE_H
#define MRUBY_GPU_CAMERA_V4L2_CAPTURE_H

#include <stddef.h>
#include <stdint.h>

#define CAMERA_V4L2_MAX_BUFFERS 4

typedef struct camera_v4l2 {
  int      fd;                                /* -1 when closed */
  uint8_t *buffers[CAMERA_V4L2_MAX_BUFFERS];  /* the driver's buffers, mapped */
  size_t   lengths[CAMERA_V4L2_MAX_BUFFERS];
  uint32_t n_buffers;
  uint32_t width;                             /* what the driver chose */
  uint32_t height;
  uint32_t stride;                            /* bytes from one row to the next */
  int      held;                              /* the buffer handed out by capture, or -1 */
  char     error[200];                        /* why the last call failed */
} camera_v4l2;

/* Open `dev`, ask for YUYV at width x height, map the buffers and start
 * streaming. The driver may choose another size: read it from cam->width and
 * cam->height. Returns 0, or -1 with cam->error set and everything closed. */
int camera_v4l2_open(camera_v4l2 *cam, const char *dev, uint32_t width, uint32_t height);

/* Wait for a frame and point `*data` at it: at least
 * stride * (height - 1) + 2 * width bytes, valid until camera_v4l2_release().
 * When several frames are waiting, the newest one is returned and the others
 * are dropped. Returns 0, or -1 with cam->error set. */
int camera_v4l2_capture(camera_v4l2 *cam, const uint8_t **data);

/* Give the frame of the last capture back to the driver. Does nothing when
 * no frame is held. */
void camera_v4l2_release(camera_v4l2 *cam);

/* Stop streaming, unmap the buffers and close the device. Safe to call
 * twice. */
void camera_v4l2_close(camera_v4l2 *cam);

#endif
