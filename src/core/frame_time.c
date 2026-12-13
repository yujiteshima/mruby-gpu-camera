/* frame_time.c -- see frame_time.h. Core C, without mruby.
 *
 * test/capi builds this file a second time, with CAMERA_V4L2_SIMULATED, so
 * that GPUCameraTest::SimCamera.now reads the simulated clock, the one the
 * simulated driver stamps its buffers with.
 */

/* clock_gettime(), also when the build asks for strict C99. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

/* This file computes times on the host, and both forms must get the same
 * bits from the same code on every machine: no contraction into fused
 * multiply-adds, which compilers may do by default where the target has
 * them (rule 8 of mruby-gpu-runtime's docs/spinel.md). */
#if defined(__clang__)
#pragma STDC FP_CONTRACT OFF
#elif defined(__GNUC__)
#pragma GCC optimize ("fp-contract=off")
#endif

#include "frame_time.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#ifdef CAMERA_V4L2_SIMULATED
#include "sim_videodev2.h"   /* must be the last include: it redirects clock_gettime() */
#endif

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
  if (!(fps >= CAMERA_TIMELINE_MIN_FPS && fps <= CAMERA_TIMELINE_MAX_FPS)) {
    snprintf(error, error_size, "fps: %g: a frame rate must be %g to %g frames a second",
             fps, CAMERA_TIMELINE_MIN_FPS, CAMERA_TIMELINE_MAX_FPS);
    return -1;
  }
  if (!(start >= -CAMERA_TIMELINE_MAX_START && start <= CAMERA_TIMELINE_MAX_START)) {
    snprintf(error, error_size, "start: %g: the time of the first frame must be within %g seconds of zero",
             start, CAMERA_TIMELINE_MAX_START);
    return -1;
  }
  tl->timed = 1;
  tl->fps   = fps;
  tl->start = start;
  return 0;
}

int camera_timeline_check(const camera_timeline *tl, uint64_t frames, char *error, size_t error_size) {
  if (!tl->timed || frames == 0) return 0;
  double last = camera_timeline_at(tl, frames - 1);
  if (!(last >= -CAMERA_TIMELINE_MAX_TIME && last <= CAMERA_TIMELINE_MAX_TIME)) {
    snprintf(error, error_size,
             "fps: %g, start: %g: the last of the %.0f frames would be at %g seconds, past the %g that a time may be",
             tl->fps, tl->start, (double)frames, last, CAMERA_TIMELINE_MAX_TIME);
    return -1;
  }
  return 0;
}

double camera_timeline_at(const camera_timeline *tl, uint64_t frame) {
  return tl->start + (double)frame / tl->fps;
}
