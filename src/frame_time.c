/* frame_time.c -- see frame_time.h. Core C, without mruby. */

/* clock_gettime(), also when the build asks for strict C99. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "frame_time.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

int camera_time_now(double *seconds, char *error, size_t error_size) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    snprintf(error, error_size, "clock_gettime(CLOCK_MONOTONIC): %s", strerror(errno));
    return -1;
  }
  *seconds = (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
  return 0;
}

double camera_time_from_us(int64_t us) {
  /* One division of two exact values: the double nearest to the time. */
  return (double)us / 1000000.0;
}

int camera_timeline_set(camera_timeline *tl, double fps, double start, char *error, size_t error_size) {
  tl->timed = 0;
  tl->fps   = 0.0;
  tl->start = 0.0;
  /* The comparisons are false for a NaN, which is refused with the rest. */
  if (!(fps > 0.0 && fps <= CAMERA_TIMELINE_MAX_FPS)) {
    snprintf(error, error_size, "fps: %g: a frame rate must be more than 0 and at most %g frames a second",
             fps, CAMERA_TIMELINE_MAX_FPS);
    return -1;
  }
  if (!isfinite(start)) {
    snprintf(error, error_size, "start: %g: the time of the first frame must be a finite number of seconds", start);
    return -1;
  }
  tl->timed = 1;
  tl->fps   = fps;
  tl->start = start;
  return 0;
}

double camera_timeline_at(const camera_timeline *tl, uint64_t frame) {
  return tl->start + (double)frame / tl->fps;
}
