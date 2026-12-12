/* frame_time.h -- the clock of a frame's timestamp, and the times of the
 * frames of a recording.
 *
 * Core C: nothing here knows about mruby or the GPU. A function that can fail
 * returns 0, or -1 with the reason written into `error`.
 *
 * Every time is in seconds on CLOCK_MONOTONIC, as a double: the clock of a
 * V4L2 buffer's timestamp (V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC), and the one
 * another sensor's samples are stamped with to be lined up with frames. A
 * double holds such a time to a microsecond for 285 years of uptime.
 */
#ifndef MRUBY_GPU_CAMERA_FRAME_TIME_H
#define MRUBY_GPU_CAMERA_FRAME_TIME_H

#include <stddef.h>
#include <stdint.h>

#define CAMERA_TIME_ERROR_SIZE 160

/* The frame rates a recording may be given, in frames a second; the largest
 * time its first frame may have, in seconds either side of zero (about 31
 * years); and the largest time any of its frames may have. Up to that last
 * one, 2**32 seconds, a double holds a time to better than a microsecond, so
 * each frame of a timeline is at a time of its own. */
#define CAMERA_TIMELINE_MIN_FPS   0.001
#define CAMERA_TIMELINE_MAX_FPS   1000000.0
#define CAMERA_TIMELINE_MAX_START 1e9
#define CAMERA_TIMELINE_MAX_TIME  4294967296.0

/* Read CLOCK_MONOTONIC into `*seconds`. */
int camera_time_now(double *seconds, char *error, size_t error_size);

/* A time in microseconds, as V4L2 gives it, in seconds. */
double camera_time_from_us(int64_t us);

/* The times of the frames of a recording: frame n was captured at
 * start + n / fps. A recording carries no times, so they follow from what
 * the caller says about it. */
typedef struct camera_timeline {
  int    timed;   /* 0: the frames have no times */
  double fps;     /* frames a second */
  double start;   /* the time of frame 0, in seconds */
} camera_timeline;

/* Set the timeline. `fps` must be CAMERA_TIMELINE_MIN_FPS to
 * CAMERA_TIMELINE_MAX_FPS, and `start` within CAMERA_TIMELINE_MAX_START of
 * zero. On failure the timeline is left without times. */
int camera_timeline_set(camera_timeline *tl, double fps, double start, char *error, size_t error_size);

/* Check that a recording of `frames` frames fits the timeline: that its last
 * frame is at most CAMERA_TIMELINE_MAX_TIME from zero. Passes for a timeline
 * without times. */
int camera_timeline_check(const camera_timeline *tl, uint64_t frames, char *error, size_t error_size);

/* The time of frame `frame`. Only for a timeline that is timed. Each time is
 * computed from the frame's number, not added up, so the error does not grow
 * along the recording. */
double camera_timeline_at(const camera_timeline *tl, uint64_t frame);

#endif
