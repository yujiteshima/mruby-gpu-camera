/* v4l2_capture.c -- YUYV frames from a V4L2 device, through mmap buffers.
 * See v4l2_capture.h. The whole file is left out where there is no V4L2.
 */
#ifdef __linux__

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
#include <linux/videodev2.h>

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

static int64_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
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
  cam->width  = fmt.fmt.pix.width;
  cam->height = fmt.fmt.pix.height;
  cam->stride = fmt.fmt.pix.bytesperline;
  if (cam->stride < cam->width * 2) cam->stride = cam->width * 2;

  struct v4l2_requestbuffers req;
  memset(&req, 0, sizeof(req));
  req.count  = CAMERA_V4L2_MAX_BUFFERS;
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
  /* A driver may give more than was asked for; the extra ones stay unused. */
  uint32_t count = req.count < CAMERA_V4L2_MAX_BUFFERS ? req.count : CAMERA_V4L2_MAX_BUFFERS;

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

int camera_v4l2_capture(camera_v4l2 *cam, const uint8_t **data) {
  if (cam->fd < 0) return fail(cam, "the device is closed");
  camera_v4l2_release(cam);

  const int64_t deadline = now_ms() + CAPTURE_TIMEOUT_MS;
  int      newest  = -1;   /* the newest good frame taken so far */
  uint32_t taken   = 0;    /* buffers taken since the last wait */
  uint32_t dropped = 0;    /* frames the driver marked bad, or cut short */

  for (;;) {
    struct v4l2_buffer buf;
    int r = dequeue(cam, &buf);
    if (r < 0) {
      fail_errno(cam, "VIDIOC_DQBUF");
      if (newest >= 0) enqueue(cam, (uint32_t)newest);
      return -1;
    }
    if (r == 1) {
      /* A newer frame replaces the one in hand. */
      taken++;
      if (newest >= 0) enqueue(cam, (uint32_t)newest);
      newest = -1;
      if (buf.index >= cam->n_buffers) {
        return fail(cam, "the driver returned a buffer that was never queued");
      }
      if ((buf.flags & V4L2_BUF_FLAG_ERROR) || buf.bytesused < frame_bytes(cam)) {
        dropped++;
        enqueue(cam, buf.index);
      } else {
        newest = (int)buf.index;
      }
      continue;   /* is there a newer one still? */
    }

    /* Nothing more is waiting. The frame in hand is the newest, unless every
     * buffer was full: then the driver had nowhere to put new frames for a
     * while, and even the newest of them is old. In that case give it back
     * and wait for the next one. */
    if (newest >= 0 && (taken < cam->n_buffers || cam->n_buffers == 1)) break;
    if (newest >= 0) {
      enqueue(cam, (uint32_t)newest);
      newest = -1;
    }
    taken = 0;

    int64_t left = deadline - now_ms();
    struct pollfd pfd = { .fd = cam->fd, .events = POLLIN };
    int n = left > 0 ? poll(&pfd, 1, (int)left) : 0;
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) return fail_errno(cam, "poll");
    if (n == 0) {
      snprintf(cam->error, sizeof(cam->error),
               "no frame within %d ms (%u incomplete frames were dropped)",
               CAPTURE_TIMEOUT_MS, (unsigned)dropped);
      return -1;
    }
  }

  cam->held = newest;
  *data = cam->buffers[newest];
  return 0;
}

void camera_v4l2_release(camera_v4l2 *cam) {
  if (cam->fd >= 0 && cam->held >= 0) enqueue(cam, (uint32_t)cam->held);
  cam->held = -1;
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
