/* sim_videodev2.h -- stands in for <linux/videodev2.h> when
 * src/core/v4l2_capture.c is built against the simulated driver (sim_driver.c).
 *
 * It declares only what v4l2_capture.c uses. It is the last header that file
 * includes, so the redirects at the bottom apply to its code and not to the
 * system headers before it.
 *
 * Adapted from the harness written for the review of pull request #4.
 */
#ifndef MRUBY_GPU_CAMERA_SIM_VIDEODEV2_H
#define MRUBY_GPU_CAMERA_SIM_VIDEODEV2_H

#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>

#define V4L2_CAP_VIDEO_CAPTURE 0x00000001u
#define V4L2_CAP_STREAMING     0x04000000u
#define V4L2_CAP_DEVICE_CAPS   0x80000000u
#define V4L2_CAP_TIMEPERFRAME  0x1000u

enum v4l2_buf_type { V4L2_BUF_TYPE_VIDEO_CAPTURE = 1 };
enum v4l2_memory   { V4L2_MEMORY_MMAP = 1 };
enum v4l2_field    { V4L2_FIELD_ANY = 0, V4L2_FIELD_NONE = 1, V4L2_FIELD_INTERLACED = 4 };

#define v4l2_fourcc(a, b, c, d) \
  ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#define V4L2_PIX_FMT_YUYV  v4l2_fourcc('Y', 'U', 'Y', 'V')
#define V4L2_PIX_FMT_MJPEG v4l2_fourcc('M', 'J', 'P', 'G')

#define V4L2_BUF_FLAG_ERROR               0x00000040u
#define V4L2_BUF_FLAG_TIMESTAMP_MASK      0x0000e000u
#define V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC 0x00002000u
#define V4L2_BUF_FLAG_TIMESTAMP_COPY      0x00004000u

struct v4l2_capability {
  uint8_t  driver[16], card[32], bus_info[32];
  uint32_t version, capabilities, device_caps, reserved[3];
};
struct v4l2_pix_format {
  uint32_t width, height, pixelformat, field, bytesperline, sizeimage, colorspace, priv, flags;
  uint32_t ycbcr_enc, quantization, xfer_func;
};
struct v4l2_format {
  uint32_t type;
  union { struct v4l2_pix_format pix; uint8_t raw_data[200]; } fmt;
};
struct v4l2_fract { uint32_t numerator, denominator; };
struct v4l2_captureparm {
  uint32_t capability, capturemode;
  struct v4l2_fract timeperframe;
  uint32_t extendedmode, readbuffers, reserved[4];
};
struct v4l2_streamparm {
  uint32_t type;
  union { struct v4l2_captureparm capture; uint8_t raw_data[200]; } parm;
};
struct v4l2_requestbuffers { uint32_t count, type, memory, capabilities, reserved[1]; };
struct v4l2_buffer {
  uint32_t index, type, bytesused, flags, field;
  struct timeval timestamp;
  uint32_t sequence, memory;
  union { uint32_t offset; unsigned long userptr; } m;
  uint32_t length, reserved2, reserved;
};

#define VIDIOC_QUERYCAP  0x101ul
#define VIDIOC_S_FMT     0x102ul
#define VIDIOC_REQBUFS   0x103ul
#define VIDIOC_QUERYBUF  0x104ul
#define VIDIOC_QBUF      0x105ul
#define VIDIOC_DQBUF     0x106ul
#define VIDIOC_STREAMON  0x107ul
#define VIDIOC_STREAMOFF 0x108ul
#define VIDIOC_G_PARM    0x109ul

int   sim_open(const char *path, int flags, ...);
int   sim_close(int fd);
int   sim_ioctl(int fd, unsigned long request, void *arg);
int   sim_poll(struct pollfd *fds, nfds_t n, int timeout_ms);
void *sim_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off);
int   sim_munmap(void *addr, size_t len);
int   sim_clock_gettime(int clock, struct timespec *ts);

#ifndef SIM_DRIVER_ITSELF
#define open(...)           sim_open(__VA_ARGS__)
#define close(fd)           sim_close(fd)
#define ioctl(fd, r, a)     sim_ioctl(fd, r, a)
#define poll(f, n, t)       sim_poll(f, n, t)
#define mmap(...)           sim_mmap(__VA_ARGS__)
#define munmap(a, l)        sim_munmap(a, l)
#define clock_gettime(c, t) sim_clock_gettime(c, t)
#endif

#endif
