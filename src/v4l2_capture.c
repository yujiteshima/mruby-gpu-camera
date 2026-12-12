/* v4l2_capture.c -- YUYV frames from a V4L2 device, through mmap buffers.
 * See v4l2_capture.h. The whole file is left out where there is no V4L2.
 *
 * test/capi builds this file a second time, with CAMERA_V4L2_SIMULATED, against
 * a simulated driver (test/capi/src/sim_videodev2.h), so that the capture
 * loop is tested without a camera, on every system.
 */
#if defined(__linux__) || defined(CAMERA_V4L2_SIMULATED)

/* clock_gettime() and O_CLOEXEC, also when the build asks for strict C99. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "v4l2_capture.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#ifdef CAMERA_V4L2_SIMULATED
#include "sim_videodev2.h"   /* must be the last include: it redirects ioctl() and others */
#else
#include <linux/videodev2.h>
#endif

/* How long a capture waits for a frame. A camera that has just been opened
 * can take a second or two to deliver its first one. */
#define CAPTURE_TIMEOUT_MS 5000

static int xioctl(int fd, unsigned long request, void *arg) {
  int r;
  do {
    r = ioctl(fd, request, arg);
  } while (r == -1 && errno == EINTR);
  return r;
}

/* Record "<what>: <errno in words>" and return -1. */
static int fail_errno(camera_v4l2 *cam, const char *what) {
  snprintf(cam->error, sizeof(cam->error), "%s: %s", what, strerror(errno));
  return -1;
}

static int fail(camera_v4l2 *cam, const char *message) {
  snprintf(cam->error, sizeof(cam->error), "%s", message);
  return -1;
}

/* The bytes a frame must have: every row but the last is `stride` long. */
static size_t frame_bytes(const camera_v4l2 *cam) {
  return (size_t)cam->stride * (cam->height - 1) + (size_t)cam->width * 2;
}

/* Give a buffer (back) to the driver. A buffer whose QBUF fails is lost to
 * the capture, so every caller reports the failure. */
static int enqueue(camera_v4l2 *cam, uint32_t index) {
  struct v4l2_buffer buf;
  memset(&buf, 0, sizeof(buf));
  buf.type   = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  buf.memory = V4L2_MEMORY_MMAP;
  buf.index  = index;
  return xioctl(cam->fd, VIDIOC_QBUF, &buf);
}

/* Take a filled buffer if one is waiting: 1 with `*buf` set, 0 when none is
 * (the device is opened O_NONBLOCK), -1 on an error. */
static int dequeue(camera_v4l2 *cam, struct v4l2_buffer *buf) {
  memset(buf, 0, sizeof(*buf));
  buf->type   = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  buf->memory = V4L2_MEMORY_MMAP;
  if (xioctl(cam->fd, VIDIOC_DQBUF, buf) == 0) return 1;
  return errno == EAGAIN ? 0 : -1;
}

/* CLOCK_MONOTONIC in microseconds: the clock of the driver's timestamps. */
static int64_t now_us(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

int camera_v4l2_open(camera_v4l2 *cam, const char *dev, uint32_t width, uint32_t height) {
  memset(cam, 0, sizeof(*cam));
  cam->fd   = -1;
  cam->held = -1;

  cam->fd = open(dev, O_RDWR | O_NONBLOCK | O_CLOEXEC);
  if (cam->fd < 0) return fail_errno(cam, "open");

  struct v4l2_capability cap;
  memset(&cap, 0, sizeof(cap));
  if (xioctl(cam->fd, VIDIOC_QUERYCAP, &cap) < 0) {
    if (errno == ENOTTY || errno == EINVAL) fail(cam, "not a V4L2 device");
    else fail_errno(cam, "VIDIOC_QUERYCAP");
    goto error;
  }
  uint32_t caps = (cap.capabilities & V4L2_CAP_DEVICE_CAPS) ? cap.device_caps : cap.capabilities;
  if (!(caps & V4L2_CAP_VIDEO_CAPTURE)) {
    /* A UVC camera has a second node that carries metadata only. */
    fail(cam, "not a video capture device (a camera can have several /dev/video* nodes; try another)");
    goto error;
  }
  if (!(caps & V4L2_CAP_STREAMING)) {
    fail(cam, "the device does not support mmap streaming");
    goto error;
  }

  /* Ask for YUYV. The driver answers with what it will really deliver. */
  struct v4l2_format fmt;
  memset(&fmt, 0, sizeof(fmt));
  fmt.type                = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  fmt.fmt.pix.width       = width;
  fmt.fmt.pix.height      = height;
  fmt.fmt.pix.pixelformat = V4L2_PIX_FMT_YUYV;
  fmt.fmt.pix.field       = V4L2_FIELD_ANY;
  if (xioctl(cam->fd, VIDIOC_S_FMT, &fmt) < 0) {
    fail_errno(cam, "VIDIOC_S_FMT");
    goto error;
  }
  if (fmt.fmt.pix.pixelformat != V4L2_PIX_FMT_YUYV) {
    uint32_t f = fmt.fmt.pix.pixelformat;
    snprintf(cam->error, sizeof(cam->error),
             "the device does not offer YUYV (it chose '%c%c%c%c')",
             (int)(f & 0xff), (int)((f >> 8) & 0xff), (int)((f >> 16) & 0xff), (int)((f >> 24) & 0x7f));
    goto error;
  }
  if (fmt.fmt.pix.width == 0 || fmt.fmt.pix.height == 0) {
    fail(cam, "the device chose an empty frame");
    goto error;
  }
  if (fmt.fmt.pix.field != V4L2_FIELD_NONE && fmt.fmt.pix.field != V4L2_FIELD_ANY) {
    /* Interlaced: a buffer would hold one field, or two woven together. */
    snprintf(cam->error, sizeof(cam->error),
             "the device delivers interlaced video (V4L2 field %u), which is not supported",
             (unsigned)fmt.fmt.pix.field);
    goto error;
  }
  cam->width  = fmt.fmt.pix.width;
  cam->height = fmt.fmt.pix.height;
  cam->stride = fmt.fmt.pix.bytesperline;
  if (cam->stride < cam->width * 2) cam->stride = cam->width * 2;

  /* The frame period the driver announces, if it does: a first value for
   * judging how old a frame is. The frames' own timestamps correct it. */
  struct v4l2_streamparm parm;
  memset(&parm, 0, sizeof(parm));
  parm.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  if (xioctl(cam->fd, VIDIOC_G_PARM, &parm) == 0 &&
      (parm.parm.capture.capability & V4L2_CAP_TIMEPERFRAME) &&
      parm.parm.capture.timeperframe.numerator > 0 &&
      parm.parm.capture.timeperframe.denominator > 0) {
    cam->period_us = (int64_t)parm.parm.capture.timeperframe.numerator * 1000000 /
                     parm.parm.capture.timeperframe.denominator;
  }

  struct v4l2_requestbuffers req;
  memset(&req, 0, sizeof(req));
  req.count  = CAMERA_V4L2_BUFFERS;
  req.type   = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  req.memory = V4L2_MEMORY_MMAP;
  if (xioctl(cam->fd, VIDIOC_REQBUFS, &req) < 0) {
    fail_errno(cam, "VIDIOC_REQBUFS");
    goto error;
  }
  if (req.count == 0) {
    fail(cam, "the driver gave no buffers");
    goto error;
  }
  /* A driver may give more than was asked for, when it needs more to start.
   * All of them are mapped and queued. */
  if (req.count > CAMERA_V4L2_MAX_BUFFERS) {
    snprintf(cam->error, sizeof(cam->error), "the driver wants %u buffers, more than the %d this gem maps",
             (unsigned)req.count, CAMERA_V4L2_MAX_BUFFERS);
    goto error;
  }
  uint32_t count = req.count;

  for (uint32_t i = 0; i < count; i++) {
    struct v4l2_buffer buf;
    memset(&buf, 0, sizeof(buf));
    buf.type   = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    buf.memory = V4L2_MEMORY_MMAP;
    buf.index  = i;
    if (xioctl(cam->fd, VIDIOC_QUERYBUF, &buf) < 0) {
      fail_errno(cam, "VIDIOC_QUERYBUF");
      goto error;
    }
    if (buf.length < frame_bytes(cam)) {
      fail(cam, "the driver's buffers are smaller than a frame");
      goto error;
    }
    void *p = mmap(NULL, buf.length, PROT_READ | PROT_WRITE, MAP_SHARED, cam->fd, buf.m.offset);
    if (p == MAP_FAILED) {
      fail_errno(cam, "mmap");
      goto error;
    }
    cam->buffers[i] = (uint8_t *)p;
    cam->lengths[i] = buf.length;
    cam->n_buffers  = i + 1;   /* what camera_v4l2_close() unmaps */
  }

  for (uint32_t i = 0; i < cam->n_buffers; i++) {
    if (enqueue(cam, i) < 0) {
      fail_errno(cam, "VIDIOC_QBUF");
      goto error;
    }
  }

  enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
  if (xioctl(cam->fd, VIDIOC_STREAMON, &type) < 0) {
    fail_errno(cam, "VIDIOC_STREAMON");
    goto error;
  }
  return 0;

error:
  camera_v4l2_close(cam);   /* keeps cam->error */
  return -1;
}

/* Learn the frame period from two frames' timestamps and sequence numbers.
 * The sequence number counts the frames the driver dropped as well, so the
 * period stays right when buffers ran out. A driver that does not count them
 * would give a period that is too long; it is let grow only to twice the
 * last value at a time. */
static void note_frame(camera_v4l2 *cam, int64_t ts_us, uint32_t sequence) {
  if (cam->have_last && sequence > cam->last_sequence && ts_us > cam->last_ts_us) {
    int64_t period = (ts_us - cam->last_ts_us) / (int64_t)(sequence - cam->last_sequence);
    if (cam->period_us > 0 && period > 2 * cam->period_us) period = 2 * cam->period_us;
    if (period > 0) cam->period_us = period;
  }
  cam->have_last     = 1;
  cam->last_ts_us    = ts_us;
  cam->last_sequence = sequence;
}

/* Whether a buffer's timestamp is a time on CLOCK_MONOTONIC. `now` is the
 * clock when the buffer was taken, and `waited` says that this capture has
 * waited for a frame before it took this one.
 *
 * The flag alone does not say so. uvcvideo's `clock` parameter can be set to
 * the date's clock while the driver runs, and the buffers are then stamped
 * with the date and still flagged as monotonic; a driver can also leave the
 * timestamp at zero, or stamp with a clock that is behind.
 *
 * - A frame cannot have been captured after it was taken, so a timestamp more
 *   than CAMERA_V4L2_STAMP_AHEAD_US ahead of the clock is not on it: the date
 *   is decades ahead of any uptime.
 * - A timestamp that is behind the clock may belong to a frame that waited
 *   in the driver while the program was away. But a frame that arrived while
 *   this capture waited for it has not waited: it is as old as its transfer.
 *   If its timestamp is further behind than CAMERA_V4L2_STAMP_BEHIND_US and
 *   CAMERA_V4L2_STAMP_BEHIND_PERIODS frame periods, the driver's clock is
 *   behind. That is remembered in cam->stamps_behind, until such a frame has
 *   a timestamp that is not, and while it holds, a timestamp that far behind
 *   is not believed for a frame that did wait either.
 *
 * A frame whose timestamp is not usable is judged old by the count of full
 * buffers (is_stale()). Believed, a timestamp that is always behind would
 * make every frame old, and no capture would ever return one. */
static int stamp_is_usable(camera_v4l2 *cam, uint32_t flags, int64_t ts_us, int64_t now, int waited) {
  if ((flags & V4L2_BUF_FLAG_TIMESTAMP_MASK) != V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC) return 0;
  if (ts_us <= 0 || ts_us > now + CAMERA_V4L2_STAMP_AHEAD_US) return 0;

  int64_t bound = CAMERA_V4L2_STAMP_BEHIND_PERIODS * cam->period_us;
  if (bound < CAMERA_V4L2_STAMP_BEHIND_US) bound = CAMERA_V4L2_STAMP_BEHIND_US;
  int behind = now - ts_us > bound;
  if (waited) cam->stamps_behind = behind;
  return !(behind && cam->stamps_behind);
}

/* Whether the newest frame in hand is too old to return.
 *
 * With timestamps on CLOCK_MONOTONIC and a known frame period, a frame is
 * fresh while it is at most CAMERA_V4L2_FRESH_PERIODS periods old. Three
 * covers the frame that is the newest there can be (its age is the transfer
 * time plus up to one period, so up to two periods) and the same frame when
 * the one after it was bad.
 *
 * Without them, only the count is left: when every buffer was full, the
 * driver had nowhere to put new frames for an unknown time. */
static int is_stale(const camera_v4l2 *cam, int timed, int64_t ts_us, uint32_t taken) {
  if (timed && cam->period_us > 0) {
    return now_us() - ts_us > CAMERA_V4L2_FRESH_PERIODS * cam->period_us;
  }
  return cam->n_buffers > 1 && taken >= cam->n_buffers;
}

int camera_v4l2_capture(camera_v4l2 *cam, const uint8_t **data) {
  if (cam->fd < 0) return fail(cam, "the device is closed");
  if (camera_v4l2_release(cam) < 0) return -1;

  const int64_t deadline = now_us() + (int64_t)CAPTURE_TIMEOUT_MS * 1000;
  int      newest       = -1;   /* the newest good frame taken so far */
  int      newest_timed = 0;    /* its timestamp is on CLOCK_MONOTONIC */
  int64_t  newest_ts    = 0;    /* its time on that clock: the driver's, or else when it was taken */
  uint32_t taken        = 0;    /* buffers taken since the last wait */
  uint32_t dropped      = 0;    /* frames the driver marked bad, or cut short */
  int      waited       = 0;    /* this capture has waited for a frame */

  for (;;) {
    /* On every pass, not only before a wait: a driver that hands each buffer
     * straight back as bad (a camera that was unplugged) never says EAGAIN. */
    int64_t left = deadline - now_us();
    if (left <= 0) {
      snprintf(cam->error, sizeof(cam->error),
               "no frame within %d ms (%u incomplete frames were dropped)",
               CAPTURE_TIMEOUT_MS, (unsigned)dropped);
      goto error;
    }

    struct v4l2_buffer buf;
    int r = dequeue(cam, &buf);
    if (r < 0) {
      fail_errno(cam, "VIDIOC_DQBUF");
      goto error;
    }
    if (r == 1) {
      taken++;
      if (buf.index >= cam->n_buffers) {
        fail(cam, "the driver returned a buffer that was never queued");
        goto error;
      }
      if ((buf.flags & V4L2_BUF_FLAG_ERROR) || buf.bytesused < frame_bytes(cam)) {
        /* A bad frame goes back. The good one in hand, if any, is kept. */
        dropped++;
        if (enqueue(cam, buf.index) < 0) {
          fail_errno(cam, "VIDIOC_QBUF");
          goto error;
        }
        continue;
      }
      /* A newer good frame replaces the one in hand. */
      if (newest >= 0 && enqueue(cam, (uint32_t)newest) < 0) {
        newest = (int)buf.index;   /* so that the error path gives this one back */
        fail_errno(cam, "VIDIOC_QBUF");
        goto error;
      }
      newest       = (int)buf.index;
      const int64_t taken_at = now_us();
      newest_ts    = (int64_t)buf.timestamp.tv_sec * 1000000 + buf.timestamp.tv_usec;
      newest_timed = stamp_is_usable(cam, buf.flags, newest_ts, taken_at, waited);
      if (newest_timed) {
        note_frame(cam, newest_ts, buf.sequence);
      } else {
        /* A timestamp on another clock cannot be compared with anything
         * here. What is known is that the frame was complete by now. */
        newest_ts = taken_at;
      }
      continue;   /* is there a newer one still? */
    }

    /* Nothing more is waiting. */
    if (newest >= 0) {
      if (!is_stale(cam, newest_timed, newest_ts, taken)) break;
      /* The program was away for longer than the buffers last, and newer
       * frames were dropped meanwhile: give this one back and wait. */
      int index = newest;
      newest = -1;
      if (enqueue(cam, (uint32_t)index) < 0) {
        fail_errno(cam, "VIDIOC_QBUF");
        goto error;
      }
    }
    taken  = 0;
    waited = 1;

    struct pollfd pfd = { .fd = cam->fd, .events = POLLIN };
    int n = poll(&pfd, 1, (int)((left + 999) / 1000));
    if (n < 0 && errno != EINTR) {
      fail_errno(cam, "poll");
      goto error;
    }
  }

  cam->held            = newest;
  cam->frame_ts_us     = newest_ts;
  cam->frame_ts_driver = newest_timed;
  *data = cam->buffers[newest];
  return 0;

error:
  /* Keep the message of the first failure. */
  if (newest >= 0) enqueue(cam, (uint32_t)newest);
  return -1;
}

int camera_v4l2_release(camera_v4l2 *cam) {
  int held = cam->held;
  cam->held = -1;
  if (cam->fd < 0 || held < 0) return 0;
  if (enqueue(cam, (uint32_t)held) < 0) return fail_errno(cam, "VIDIOC_QBUF");
  return 0;
}

void camera_v4l2_close(camera_v4l2 *cam) {
  if (cam->fd >= 0) {
    enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    xioctl(cam->fd, VIDIOC_STREAMOFF, &type);
  }
  for (uint32_t i = 0; i < cam->n_buffers; i++) {
    if (cam->buffers[i]) munmap(cam->buffers[i], cam->lengths[i]);
    cam->buffers[i] = NULL;
  }
  cam->n_buffers = 0;
  cam->held = -1;
  if (cam->fd >= 0) {
    close(cam->fd);
    cam->fd = -1;
  }
}

#else

/* ISO C does not allow an empty translation unit. */
typedef int camera_v4l2_not_built;

#endif /* __linux__ */
