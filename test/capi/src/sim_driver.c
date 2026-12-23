/* sim_driver.c -- a simulated V4L2 capture driver, in simulated time.
 *
 * src/core/v4l2_capture.c is built against it (sim_capture.c), so the
 * capture loop runs without a camera: test/camera_test.rb opens
 * GPUCameraTest::SimCamera, moves the clock with sim_pause, and looks at
 * which frame each read returns and how long it waited.
 *
 * The model is the kernel's buffer queue (videobuf2) with the timing of a UVC
 * camera:
 *
 *  - Frame k starts at t0 + k * period and is complete `transfer` later.
 *  - A frame goes into a buffer only if one is queued when the frame starts;
 *    otherwise the frame is dropped. A buffer queued in the middle of a frame
 *    waits for the next frame's start.
 *  - A buffer's timestamp is its frame's start, on the simulated
 *    CLOCK_MONOTONIC, and its sequence number is k, so dropped frames count.
 *  - The clock starts at an uptime of ten days and a fraction, so that the
 *    times have the size they have on a machine that has been up for a while.
 *  - Time moves only when the code under test calls the driver (5 us a call),
 *    waits in poll(), or the test pauses.
 *
 * Adapted from the harness written for the review of pull request #4.
 */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L   /* struct timespec and poll() under strict C99 */
#endif

#define SIM_DRIVER_ITSELF
#include "sim_videodev2.h"

#include <mruby.h>
#include <mruby/hash.h>
#include <mruby/string.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

#define SIM_MAX_BUFFERS 16
#define SIM_FIFO 4096
#define SIM_NEVER INT64_MAX
#define SIM_UPTIME_US INT64_C(864000123457)   /* the clock at sim_reset: ten days and 0.123457 s */
#define SIM_QBUF_ERRNO EIO                    /* the errno of a QBUF that qbuf_fail_next makes fail */

enum { BUF_USER, BUF_QUEUED, BUF_ACTIVE, BUF_DONE };

static struct {
  int64_t  now_us;
  /* the device */
  uint32_t width, height, stride, pixelformat, field;
  uint32_t reqbufs_count;     /* buffers the driver gives; 0 means as many as asked */
  uint32_t buf_length;        /* 0 means stride * height */
  int64_t  period_us, transfer_us, ioctl_cost_us, startup_us;
  int64_t  parm_period_us;    /* what G_PARM announces; 0 means the true period */
  int      no_parm;           /* G_PARM fails */
  int      no_monotonic;      /* timestamps are not flagged as CLOCK_MONOTONIC */
  int      copy_flag;         /* timestamps are flagged as copied from an output buffer */
  int64_t  ts_offset_us;      /* added to each timestamp, which stays flagged as CLOCK_MONOTONIC:
                               * uvcvideo with clock=realtime stamps with the date */
  int      ts_zero;           /* every timestamp is zero, and flagged as CLOCK_MONOTONIC */
  int      seq_skips_dropped; /* the sequence number does not count dropped frames */
  /* faults */
  int64_t  bad_frame;         /* this frame is flagged ERROR; -1 for none */
  int      all_short;         /* every frame has half its bytes */
  int64_t  stall_after;       /* no frame starts after this one */
  int      unplugged;         /* every queued buffer comes straight back as ERROR */
  int      qbuf_fail_next;    /* this many QBUF calls fail with SIM_QBUF_ERRNO */
  int      eintr_polls;       /* this many poll calls are interrupted */
  int64_t  ioctl_limit;       /* after this many calls every ioctl fails, so that a loop
                               * without end fails a test and does not hang it */
  /* the picture */
  int      chroma;            /* the chroma says which pixel and frame it is of, and is not 0x80 */
  /* state */
  int      nbuf;
  int      state[SIM_MAX_BUFFERS];
  uint8_t *mem[SIM_MAX_BUFFERS];
  int64_t  frame[SIM_MAX_BUFFERS];
  uint32_t flags[SIM_MAX_BUFFERS], bytesused[SIM_MAX_BUFFERS], sequence[SIM_MAX_BUFFERS];
  int      queued[SIM_FIFO]; int queued_head, queued_tail;
  int      done[SIM_FIFO];   int done_head, done_tail;
  int      active; int64_t active_frame;
  int      streaming;
  int64_t  t0_us, next_frame, last_good_done, delivered;
  int64_t  ioctl_calls, qbuf_failed;
} S;

/* Read by the simulated build of the core (src/core/gpu_camera_core.c, which
 * src/camera.c takes in then): the next copy into a buffer raises, the next
 * conversion to RGB raises, and a row of that conversion's dispatch has at
 * most this many workgroups (0: as many as the device allows), so that a
 * small frame takes the path of one that is too large for one row. */
int sim_fail_next_copy;
int sim_fail_next_dispatch;
int sim_max_groups;

static void sim_reset(void) {
  for (int i = 0; i < SIM_MAX_BUFFERS; i++) free(S.mem[i]);
  memset(&S, 0, sizeof(S));
  S.width = 64; S.height = 48; S.pixelformat = V4L2_PIX_FMT_YUYV; S.field = V4L2_FIELD_NONE;
  S.period_us = 33333; S.transfer_us = 25000; S.ioctl_cost_us = 5; S.startup_us = 200000;
  S.bad_frame = -1; S.stall_after = SIM_NEVER;
  S.ioctl_limit = 4000000;   /* five simulated seconds of calls are about a million */
  S.active = -1; S.last_good_done = -1;
  S.now_us = SIM_UPTIME_US;
  sim_fail_next_copy = 0;
  sim_fail_next_dispatch = 0;
  sim_max_groups = 0;
}

static int64_t frame_start(int64_t k) { return S.t0_us + k * S.period_us; }

/* Frame k: the luma of pixel (x, y) is k + 3y + 5x, the chroma is 0x80, and
 * the padding of a row is 0xEE. So pixel (0, 0) says which frame it is. With
 * `chroma` set, the pair of pixels at 2i has U = 7k + 11y + 13i and
 * V = 200 - 3k - 5y - 9i, so the colors say it too. */
static void fill(int b, int64_t k) {
  for (uint32_t y = 0; y < S.height; y++) {
    uint8_t *row = S.mem[b] + (size_t)y * S.stride;
    for (uint32_t x = 0; x < S.width; x++) {
      row[2 * x] = (uint8_t)(k + y * 3 + x * 5);
      if (!S.chroma)       row[2 * x + 1] = 0x80;
      else if (x % 2 == 0) row[2 * x + 1] = (uint8_t)(7 * k + 11 * y + 13 * (x / 2));
      else                 row[2 * x + 1] = (uint8_t)(200 - 3 * k - 5 * y - 9 * (x / 2));
    }
    for (uint32_t p = 2 * S.width; p < S.stride; p++) row[p] = 0xEE;
  }
}

static void push_done(int b) {
  S.done[S.done_tail++ % SIM_FIFO] = b;
  S.state[b] = BUF_DONE;
}

static void return_as_error(int b) {
  S.flags[b] = V4L2_BUF_FLAG_ERROR;
  S.bytesused[b] = 0;
  push_done(b);
}

/* Let the camera run until time t. */
static void sim_advance(int64_t t) {
  while (S.streaming) {
    int64_t start = S.next_frame > S.stall_after ? SIM_NEVER : frame_start(S.next_frame);
    int64_t done  = S.active >= 0 ? frame_start(S.active_frame) + S.transfer_us : SIM_NEVER;
    int64_t next  = start < done ? start : done;
    if (next > t || next == SIM_NEVER) break;
    if (done <= start) {
      int b = S.active;
      int64_t k = S.active_frame;
      S.active = -1;
      int flagged = k == S.bad_frame;
      S.frame[b]     = k;
      S.sequence[b]  = (uint32_t)(S.seq_skips_dropped ? S.delivered : k);
      S.flags[b]     = flagged ? V4L2_BUF_FLAG_ERROR : 0;
      S.bytesused[b] = S.all_short ? S.stride * S.height / 2 : S.stride * S.height;
      S.delivered++;
      fill(b, k);
      push_done(b);
      if (!flagged && !S.all_short) S.last_good_done = k;
    } else {
      if (S.active < 0 && S.queued_head != S.queued_tail) {
        int b = S.queued[S.queued_head++ % SIM_FIFO];
        S.state[b] = BUF_ACTIVE;
        S.active = b;
        S.active_frame = S.next_frame;
      }
      S.next_frame++;
    }
  }
  if (t > S.now_us) S.now_us = t;
}

/* ---- what src/core/v4l2_capture.c calls ---- */

int sim_open(const char *path, int flags, ...) { (void)path; (void)flags; return 3; }
int sim_close(int fd) { (void)fd; return 0; }
int sim_munmap(void *addr, size_t len) { (void)addr; (void)len; return 0; }

void *sim_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
  (void)addr; (void)len; (void)prot; (void)flags; (void)fd;
  return S.mem[off / 0x100000];
}

int sim_clock_gettime(int clock, struct timespec *ts) {
  (void)clock;
  ts->tv_sec  = (time_t)(S.now_us / 1000000);
  ts->tv_nsec = (long)(S.now_us % 1000000) * 1000;
  return 0;
}

int sim_poll(struct pollfd *fds, nfds_t n, int timeout_ms) {
  (void)n;
  if (S.eintr_polls > 0) {
    S.eintr_polls--;
    sim_advance(S.now_us + 1000);
    errno = EINTR;
    return -1;
  }
  int64_t end = S.now_us + (int64_t)timeout_ms * 1000;
  for (;;) {
    sim_advance(S.now_us);
    if (S.done_head != S.done_tail) { fds->revents = POLLIN; return 1; }
    if (S.now_us >= end) { fds->revents = 0; return 0; }
    S.now_us += 100;
    if (S.now_us > end) S.now_us = end;
  }
}

int sim_ioctl(int fd, unsigned long request, void *arg) {
  (void)fd;
  if (++S.ioctl_calls > S.ioctl_limit) { errno = ELOOP; return -1; }
  sim_advance(S.now_us + S.ioctl_cost_us);

  switch (request) {
  case VIDIOC_QUERYCAP: {
    struct v4l2_capability *cap = arg;
    cap->capabilities = V4L2_CAP_VIDEO_CAPTURE | V4L2_CAP_STREAMING | V4L2_CAP_DEVICE_CAPS;
    cap->device_caps  = V4L2_CAP_VIDEO_CAPTURE | V4L2_CAP_STREAMING;
    return 0;
  }
  case VIDIOC_S_FMT: {
    struct v4l2_format *f = arg;
    if (!S.stride) S.stride = 2 * S.width;
    f->fmt.pix.width        = S.width;
    f->fmt.pix.height       = S.height;
    f->fmt.pix.pixelformat  = S.pixelformat;
    f->fmt.pix.bytesperline = S.stride;
    f->fmt.pix.sizeimage    = S.stride * S.height;
    f->fmt.pix.field        = S.field;
    return 0;
  }
  case VIDIOC_G_PARM: {
    struct v4l2_streamparm *p = arg;
    if (S.no_parm) { errno = ENOTTY; return -1; }
    p->parm.capture.capability = V4L2_CAP_TIMEPERFRAME;
    p->parm.capture.timeperframe.numerator   = (uint32_t)(S.parm_period_us ? S.parm_period_us : S.period_us);
    p->parm.capture.timeperframe.denominator = 1000000;
    return 0;
  }
  case VIDIOC_REQBUFS: {
    struct v4l2_requestbuffers *r = arg;
    S.nbuf = S.reqbufs_count ? (int)S.reqbufs_count : (int)r->count;
    if (S.nbuf > SIM_MAX_BUFFERS) S.nbuf = SIM_MAX_BUFFERS;
    r->count = (uint32_t)S.nbuf;
    for (int i = 0; i < S.nbuf; i++) {
      free(S.mem[i]);
      S.mem[i] = calloc(1, S.buf_length ? S.buf_length : (size_t)S.stride * S.height);
      S.state[i] = BUF_USER;
    }
    return 0;
  }
  case VIDIOC_QUERYBUF: {
    struct v4l2_buffer *b = arg;
    if ((int)b->index >= S.nbuf) { errno = EINVAL; return -1; }
    b->length   = S.buf_length ? S.buf_length : S.stride * S.height;
    b->m.offset = b->index * 0x100000u;
    return 0;
  }
  case VIDIOC_QBUF: {
    struct v4l2_buffer *b = arg;
    int i = (int)b->index;
    if (i >= S.nbuf || S.state[i] != BUF_USER) { errno = EINVAL; return -1; }
    if (S.qbuf_fail_next > 0) { S.qbuf_fail_next--; S.qbuf_failed++; errno = SIM_QBUF_ERRNO; return -1; }
    if (S.unplugged && S.streaming) {
      /* uvcvideo, once the camera is gone: the buffer is handed straight back. */
      return_as_error(i);
    } else {
      S.state[i] = BUF_QUEUED;
      S.queued[S.queued_tail++ % SIM_FIFO] = i;
    }
    return 0;
  }
  case VIDIOC_DQBUF: {
    struct v4l2_buffer *b = arg;
    if (!S.streaming) { errno = EINVAL; return -1; }
    if (S.done_head == S.done_tail) { errno = EAGAIN; return -1; }
    int i = S.done[S.done_head++ % SIM_FIFO];
    int64_t ts = S.ts_zero ? 0 : frame_start(S.frame[i]) + S.ts_offset_us;
    b->index     = (uint32_t)i;
    b->bytesused = S.bytesused[i];
    b->flags     = S.flags[i] | (S.copy_flag ? V4L2_BUF_FLAG_TIMESTAMP_COPY :
                                 S.no_monotonic ? 0 : V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC);
    b->sequence  = S.sequence[i];
    b->timestamp.tv_sec  = (time_t)(ts / 1000000);
    b->timestamp.tv_usec = (suseconds_t)(ts % 1000000);
    S.state[i] = BUF_USER;
    return 0;
  }
  case VIDIOC_STREAMON:
    S.streaming = 1;
    S.t0_us = S.now_us + S.startup_us;
    S.next_frame = 0;
    return 0;
  case VIDIOC_STREAMOFF:
    S.streaming = 0;
    S.queued_head = S.queued_tail = S.done_head = S.done_tail = 0;
    S.active = -1;
    for (int i = 0; i < S.nbuf; i++) S.state[i] = BUF_USER;
    return 0;
  }
  errno = ENOTTY;
  return -1;
}

/* ---- what test/camera_test.rb calls ---- */

/* GPUCameraTest.sim_reset: a new camera, 64x48 at 30 frames/s, 25 ms to
 * transfer a frame, not yet opened. Set it up with sim_set before
 * GPUCameraTest::SimCamera.open. */
static mrb_value t_sim_reset(mrb_state *mrb, mrb_value self) {
  sim_reset();
  return mrb_nil_value();
}

/* GPUCameraTest.sim_set(name, value): one setting of the simulated camera;
 * see the struct at the top of this file. */
static mrb_value t_sim_set(mrb_state *mrb, mrb_value self) {
  const char *name;
  mrb_int v;
  mrb_get_args(mrb, "zi", &name, &v);
  if      (!strcmp(name, "width"))             S.width = (uint32_t)v;
  else if (!strcmp(name, "height"))            S.height = (uint32_t)v;
  else if (!strcmp(name, "stride"))            S.stride = (uint32_t)v;
  else if (!strcmp(name, "mjpeg"))             S.pixelformat = v ? V4L2_PIX_FMT_MJPEG : V4L2_PIX_FMT_YUYV;
  else if (!strcmp(name, "interlaced"))        S.field = v ? V4L2_FIELD_INTERLACED : V4L2_FIELD_NONE;
  else if (!strcmp(name, "reqbufs"))           S.reqbufs_count = (uint32_t)v;
  else if (!strcmp(name, "buf_length"))        S.buf_length = (uint32_t)v;
  else if (!strcmp(name, "period_us"))         S.period_us = v;
  else if (!strcmp(name, "transfer_us"))       S.transfer_us = v;
  else if (!strcmp(name, "parm_period_us"))    S.parm_period_us = v;
  else if (!strcmp(name, "no_parm"))           S.no_parm = (int)v;
  else if (!strcmp(name, "no_monotonic"))      S.no_monotonic = (int)v;
  else if (!strcmp(name, "copy_flag"))         S.copy_flag = (int)v;
  else if (!strcmp(name, "ts_offset_us"))      S.ts_offset_us = v;
  else if (!strcmp(name, "ts_zero"))           S.ts_zero = (int)v;
  else if (!strcmp(name, "seq_skips_dropped")) S.seq_skips_dropped = (int)v;
  else if (!strcmp(name, "bad_frame"))         S.bad_frame = v;
  else if (!strcmp(name, "all_short"))         S.all_short = (int)v;
  else if (!strcmp(name, "stall_after"))       S.stall_after = v;
  else if (!strcmp(name, "qbuf_fail_next"))    S.qbuf_fail_next = (int)v;
  else if (!strcmp(name, "eintr_polls"))       S.eintr_polls = (int)v;
  else if (!strcmp(name, "ioctl_limit"))       { S.ioctl_limit = v; S.ioctl_calls = 0; }
  else if (!strcmp(name, "chroma"))            S.chroma = (int)v;
  else if (!strcmp(name, "fail_copy"))         sim_fail_next_copy = (int)v;
  else if (!strcmp(name, "fail_dispatch"))     sim_fail_next_dispatch = (int)v;
  else if (!strcmp(name, "max_groups"))        sim_max_groups = (int)v;
  else mrb_raisef(mrb, E_ARGUMENT_ERROR, "sim_set: unknown setting %s", name);
  return mrb_nil_value();
}

/* GPUCameraTest.sim_pause(microseconds): the program is busy for this long. */
static mrb_value t_sim_pause(mrb_state *mrb, mrb_value self) {
  mrb_int us;
  mrb_get_args(mrb, "i", &us);
  sim_advance(S.now_us + us);
  return mrb_nil_value();
}

/* GPUCameraTest.sim_unplug: the camera goes away, as uvcvideo sees it. The
 * buffers it holds come back flagged ERROR, each buffer queued later comes
 * straight back the same way, and no frame starts any more. */
static mrb_value t_sim_unplug(mrb_state *mrb, mrb_value self) {
  if (S.active >= 0) { return_as_error(S.active); S.active = -1; }
  while (S.queued_head != S.queued_tail) return_as_error(S.queued[S.queued_head++ % SIM_FIFO]);
  S.unplugged = 1;
  S.stall_after = -1;
  return mrb_nil_value();
}

static void set_int(mrb_state *mrb, mrb_value hash, const char *key, int64_t v) {
  mrb_hash_set(mrb, hash, mrb_symbol_value(mrb_intern_cstr(mrb, key)), mrb_int_value(mrb, (mrb_int)v));
}

/* GPUCameraTest.sim_state -> Hash, times in microseconds:
 *   now             the simulated clock
 *   t0, period, transfer   frame k starts at t0 + k * period and is complete transfer later
 *   last_good_done  the newest good frame that is complete, or -1
 *   in_driver       buffers the driver has: queued, being filled, or filled and waiting
 *   buffers         buffers there are
 *   ioctls          driver calls since sim_reset
 *   qbuf_failed     QBUF calls that were made to fail */
static mrb_value t_sim_state(mrb_state *mrb, mrb_value self) {
  mrb_value h = mrb_hash_new(mrb);
  int in_driver = 0;
  for (int i = 0; i < S.nbuf; i++) in_driver += S.state[i] != BUF_USER;
  set_int(mrb, h, "now", S.now_us);
  set_int(mrb, h, "t0", S.t0_us);
  set_int(mrb, h, "period", S.period_us);
  set_int(mrb, h, "transfer", S.transfer_us);
  set_int(mrb, h, "last_good_done", S.last_good_done);
  set_int(mrb, h, "in_driver", in_driver);
  set_int(mrb, h, "buffers", S.nbuf);
  set_int(mrb, h, "ioctls", S.ioctl_calls);
  set_int(mrb, h, "qbuf_failed", S.qbuf_failed);
  return h;
}

/* GPUCameraTest.sim_qbuf_error -> String: strerror() of the errno that a
 * QBUF made to fail sets, in the words of this platform's libc. For EIO,
 * glibc and macOS write "Input/output error" and Android's bionic writes
 * "I/O error". The camera passes the libc's words on as they are, so a test
 * compares its message with this. */
static mrb_value t_sim_qbuf_error(mrb_state *mrb, mrb_value self) {
  return mrb_str_new_cstr(mrb, strerror(SIM_QBUF_ERRNO));
}

void sim_camera_class_init(mrb_state *mrb);   /* sim_camera.c: GPUCameraTest::SimCamera */

void sim_driver_init(mrb_state *mrb, struct RClass *t) {
  sim_reset();
  mrb_define_module_function(mrb, t, "sim_reset",  t_sim_reset,  MRB_ARGS_NONE());
  mrb_define_module_function(mrb, t, "sim_set",    t_sim_set,    MRB_ARGS_REQ(2));
  mrb_define_module_function(mrb, t, "sim_pause",  t_sim_pause,  MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, t, "sim_unplug", t_sim_unplug, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, t, "sim_state",  t_sim_state,  MRB_ARGS_NONE());
  mrb_define_module_function(mrb, t, "sim_qbuf_error", t_sim_qbuf_error, MRB_ARGS_NONE());
  sim_camera_class_init(mrb);
}
