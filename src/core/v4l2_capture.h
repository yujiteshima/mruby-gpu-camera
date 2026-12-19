/* v4l2_capture.h -- YUYV frames from a V4L2 device, through mmap buffers.
 *
 * Linux only: v4l2_capture.c is empty elsewhere, and gpu_camera_core.c does
 * not call these functions there. Nothing here knows about mruby or the GPU.
 *
 * Moved from mruby-gpu (src/v4l2_capture.c). What changed: the dequeued
 * buffer is remembered per camera and not in a global, a failure is described
 * in `error` and not printed, the device must really give YUYV, rows may be
 * padded (`stride`), a capture returns the newest frame, if it is fresh, and
 * says when that frame was captured.
 */
#ifndef MRUBY_GPU_CAMERA_V4L2_CAPTURE_H
#define MRUBY_GPU_CAMERA_V4L2_CAPTURE_H

#include <stddef.h>
#include <stdint.h>

#define CAMERA_V4L2_BUFFERS       4   /* how many are asked for */
#define CAMERA_V4L2_MAX_BUFFERS   8   /* how many are mapped, if the driver wants more */
#define CAMERA_V4L2_FRESH_PERIODS 3   /* a frame older than this many frame periods is stale */
#define CAMERA_V4L2_STAMP_AHEAD_US 1000000   /* a timestamp further ahead of the clock than this is not on it */
#define CAMERA_V4L2_STAMP_BEHIND_US 2000000  /* nor is one further behind than this and than the periods */
#define CAMERA_V4L2_STAMP_BEHIND_PERIODS 10  /* below, on a frame that arrived while the capture waited for it */

typedef struct camera_v4l2 {
  int      fd;                                /* -1 when closed */
  uint8_t *buffers[CAMERA_V4L2_MAX_BUFFERS];  /* the driver's buffers, mapped */
  size_t   lengths[CAMERA_V4L2_MAX_BUFFERS];
  uint32_t n_buffers;
  uint32_t width;                             /* what the driver chose */
  uint32_t height;
  uint32_t stride;                            /* bytes from one row to the next */
  int      held;                              /* the buffer handed out by capture, or -1 */
  int64_t  period_us;                         /* the frame period, or 0 while unknown */
  int      have_last;                         /* the two below are set */
  int64_t  last_ts_us;                        /* the timestamp of the last good frame seen */
  uint32_t last_sequence;                     /* and its sequence number */
  int      stamps_behind;                     /* the driver's timestamps are behind the clock */
  int64_t  frame_ts_us;                       /* when the frame of the last capture was captured:
                                               * microseconds on CLOCK_MONOTONIC */
  int      frame_ts_driver;                   /* 1: that is the driver's timestamp. 0: the driver's
                                               * is not a time on that clock, and it is the clock's
                                               * reading when the frame was taken from the driver */
  char     error[200];                        /* why the last call failed */
} camera_v4l2;

/* Open `dev`, ask for YUYV at width x height, map the buffers and start
 * streaming. The driver may choose another size: read it from cam->width and
 * cam->height. Returns 0, or -1 with cam->error set and everything closed. */
int camera_v4l2_open(camera_v4l2 *cam, const char *dev, uint32_t width, uint32_t height);

/* Point `*data` at the newest frame: at least
 * stride * (height - 1) + 2 * width bytes, valid until camera_v4l2_release().
 *
 * The frames that wait are taken, and all but the newest good one go back to
 * the driver. That one is returned if it is fresh: at most
 * CAMERA_V4L2_FRESH_PERIODS frame periods old, by its timestamp. Otherwise,
 * and when no frame waits, the call waits for the next good frame. A frame
 * that the driver marked as bad, or that is too short, is skipped.
 *
 * The frame's time is left in cam->frame_ts_us, in microseconds on
 * CLOCK_MONOTONIC. It is the buffer's timestamp when the driver stamps its
 * buffers on that clock, and cam->frame_ts_driver is then 1: the buffer is
 * flagged V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC, and its timestamp is more than
 * zero, at most CAMERA_V4L2_STAMP_AHEAD_US ahead of the clock, and not from
 * a clock that is behind it (a driver can flag a timestamp of another clock
 * as monotonic; see stamp_is_usable() in v4l2_capture.c). uvcvideo's, as it
 * is set up by default, is the time the frame's first data arrived. Which
 * moment of the frame a driver stamps (V4L2_BUF_FLAG_TSTAMP_SRC_*) is not
 * looked at. Otherwise the time is the clock's reading when the frame was
 * taken from the driver, which is later than the capture by the transfer and
 * by however long the frame waited, and cam->frame_ts_driver is 0. Such a
 * frame counts as old by the number of buffers that were full, as one
 * without a timestamp does.
 *
 * Returns 0, or -1 with cam->error set and no frame held: when no good frame
 * arrives in 5 seconds, or when a call to the driver fails. A failed capture
 * leaves the time of the last one. */
int camera_v4l2_capture(camera_v4l2 *cam, const uint8_t **data);

/* Give the frame of the last capture back to the driver. Does nothing, and
 * returns 0, when no frame is held. Returns -1 with cam->error set when the
 * driver refuses the buffer. */
int camera_v4l2_release(camera_v4l2 *cam);

/* Stop streaming, unmap the buffers and close the device. Safe to call
 * twice. */
void camera_v4l2_close(camera_v4l2 *cam);

#endif
