/* camera_capi_test.c -- what test/camera_test.rb needs from C: a frame's
 * bytes, dtype and shape, read through gpu_runtime.h, a benchmark of the
 * two ways to get luma into a buffer, and a simulated camera (sim_driver.c).
 */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L   /* clock_gettime() under strict C99 */
#endif

#include <gpu_runtime.h>
#include <mruby/array.h>
#include <mruby/string.h>
#include <string.h>
#include <time.h>

#include "yuyv_luma.h"

/* GPUCameraTest.bytes(array) -> String: the buffer's bytes, element 0 first. */
static mrb_value t_bytes(mrb_state *mrb, mrb_value self) {
  mrb_value obj;
  mrb_get_args(mrb, "o", &obj);
  gpu_rt_buffer *buf = gpu_rt_buffer_get(mrb, obj);
  size_t size = gpu_rt_buffer_size(mrb, buf);
  mrb_value str = mrb_str_new(mrb, NULL, (mrb_int)size);
  if (size > 0) {
    const void *p = gpu_rt_buffer_map(mrb, buf);
    memcpy(RSTRING_PTR(str), p, size);
    gpu_rt_buffer_unmap(mrb, buf);
  }
  return str;
}

/* GPUCameraTest.dtype(array) -> "uint8", ... */
static mrb_value t_dtype(mrb_state *mrb, mrb_value self) {
  mrb_value obj;
  mrb_get_args(mrb, "o", &obj);
  gpu_rt_buffer *buf = gpu_rt_buffer_get(mrb, obj);
  return mrb_str_new_cstr(mrb, gpu_rt_dtype_name(mrb, gpu_rt_buffer_dtype(mrb, buf)));
}

/* GPUCameraTest.shape(array) -> [rows, cols] */
static mrb_value t_shape(mrb_state *mrb, mrb_value self) {
  mrb_value obj;
  mrb_get_args(mrb, "o", &obj);
  gpu_rt_buffer *buf = gpu_rt_buffer_get(mrb, obj);
  uint32_t shape[GPU_RT_MAX_DIMS];
  gpu_rt_buffer_shape(mrb, buf, shape);
  uint32_t ndim = gpu_rt_buffer_ndim(mrb, buf);
  mrb_value ary = mrb_ary_new_capa(mrb, (mrb_int)ndim);
  for (uint32_t i = 0; i < ndim; i++) mrb_ary_push(mrb, ary, mrb_fixnum_value((mrb_int)shape[i]));
  return ary;
}

static double seconds(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

/* GPUCameraTest.bench(width, height, frames) -> [create, luma, upload]
 *
 * Seconds for `frames` frames of width x height, each in a new buffer that
 * is released again:
 *
 *   create  the buffer is created, mapped and unmapped, and nothing is copied
 *   luma    what GPU::Camera#read_gray does: a [height, width] buffer, and
 *           the Y bytes written into its mapping
 *   upload  the first half of the other way: a [height, 2 * width] buffer,
 *           and the whole YUYV frame copied into its mapping. A dispatch
 *           that takes Y out on the GPU would still have to follow.
 */
static mrb_value t_bench(mrb_state *mrb, mrb_value self) {
  mrb_int width, height, frames;
  mrb_get_args(mrb, "iii", &width, &height, &frames);
  if (width < 2 || height < 1 || frames < 1 || width > 16384 || height > 16384) {
    mrb_raise(mrb, E_ARGUMENT_ERROR, "bench(width, height, frames): out of range");
  }
  gpu_rt_context *ctx = gpu_rt_context_get(mrb);

  /* The source frame lives in a String, so that the GC frees it if a call
   * below raises. */
  size_t yuyv_size = (size_t)width * (size_t)height * 2;
  mrb_value src_str = mrb_str_new(mrb, NULL, (mrb_int)yuyv_size);
  uint8_t *src = (uint8_t *)RSTRING_PTR(src_str);
  for (size_t i = 0; i < yuyv_size; i++) src[i] = (uint8_t)(i * 31 + (i >> 8));

  gpu_rt_buffer_desc luma_desc = {
    .usage = GPU_RT_BUFFER_STORAGE, .dtype = GPU_RT_DTYPE_UINT8,
    .ndim = 2, .shape = { (uint32_t)height, (uint32_t)width },
  };
  gpu_rt_buffer_desc yuyv_desc = luma_desc;
  yuyv_desc.shape[1] = (uint32_t)width * 2;

  double t[4];
  t[0] = seconds();
  for (mrb_int i = 0; i < frames; i++) {
    gpu_rt_buffer *buf = gpu_rt_buffer_create(mrb, ctx, &luma_desc);
    (void)gpu_rt_buffer_map(mrb, buf);
    gpu_rt_buffer_unmap(mrb, buf);
    gpu_rt_buffer_release(mrb, buf);
  }
  t[1] = seconds();
  for (mrb_int i = 0; i < frames; i++) {
    gpu_rt_buffer *buf = gpu_rt_buffer_create(mrb, ctx, &luma_desc);
    uint8_t *dst = (uint8_t *)gpu_rt_buffer_map(mrb, buf);
    src[0] = (uint8_t)i;   /* a different frame each time */
    camera_yuyv_luma(src, (size_t)width * 2, dst, (size_t)width, (size_t)height);
    gpu_rt_buffer_unmap(mrb, buf);
    gpu_rt_buffer_release(mrb, buf);
  }
  t[2] = seconds();
  for (mrb_int i = 0; i < frames; i++) {
    gpu_rt_buffer *buf = gpu_rt_buffer_create(mrb, ctx, &yuyv_desc);
    uint8_t *dst = (uint8_t *)gpu_rt_buffer_map(mrb, buf);
    src[0] = (uint8_t)i;
    memcpy(dst, src, yuyv_size);
    gpu_rt_buffer_unmap(mrb, buf);
    gpu_rt_buffer_release(mrb, buf);
  }
  t[3] = seconds();

  mrb_value result = mrb_ary_new_capa(mrb, 3);
  for (int i = 0; i < 3; i++) mrb_ary_push(mrb, result, mrb_float_value(mrb, t[i + 1] - t[i]));
  return result;
}

void sim_driver_init(mrb_state *mrb, struct RClass *t);   /* sim_driver.c */

void mrb_mruby_gpu_camera_capi_test_gem_init(mrb_state *mrb) {
  gpu_rt_require(mrb, 0, 1);

  struct RClass *t = mrb_define_module(mrb, "GPUCameraTest");
  mrb_define_module_function(mrb, t, "bytes", t_bytes, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, t, "dtype", t_dtype, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, t, "shape", t_shape, MRB_ARGS_REQ(1));
  mrb_define_module_function(mrb, t, "bench", t_bench, MRB_ARGS_REQ(3));

  /* The simulated camera: sim_reset, sim_set, sim_pause, sim_unplug,
   * sim_state, sim_qbuf_error, and the class GPUCameraTest::SimCamera. */
  sim_driver_init(mrb, t);
}

void mrb_mruby_gpu_camera_capi_test_gem_final(mrb_state *mrb) {
  (void)mrb;
}
