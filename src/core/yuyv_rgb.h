/* yuyv_rgb.h -- turn YUYV into RGB on the GPU, for gpu_cam_read_rgb_range().
 *
 * The host only copies a frame's rows into a buffer; shader/yuyv_to_rgb.comp
 * does the arithmetic (BT.601 in full or in limited range, README.md,
 * "Color") in one dispatch, recorded in the runtime's batch like any other.
 *
 * The functions are not static, and yuyv_rgb.c is compiled once: the
 * simulated camera of test/capi, which builds the rest of the core a second
 * time, calls these same functions and shares the pipeline.
 */
#ifndef MRUBY_GPU_CAMERA_YUYV_RGB_H
#define MRUBY_GPU_CAMERA_YUYV_RGB_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "gpu_core.h"

/* Copy `height` YUYV rows of `width` pixels from `src` to `dst`, without the
 * padding of a row, which is what the shader reads. A row of `src` starts
 * every `stride` bytes (at least 2 * width), and nothing is read after the
 * last pixel of the last row. `dst` receives 2 * width * height bytes and is
 * only written, in order, as camera_yuyv_luma() writes its own. */
static inline void
camera_yuyv_rows(const uint8_t *src, size_t stride, uint8_t *dst, size_t width, size_t height)
{
  const size_t row = 2 * width;
  if (stride == row) {
    memcpy(dst, src, row * height);
    return;
  }
  for (size_t y = 0; y < height; y++) memcpy(dst + y * row, src + y * stride, row);
}

/* Make the pipeline, or find it again. It is one for both ranges. 0, or -1
 * with the runtime's failure. The runtime's core has started. Call it before
 * each conversion, and before a device's frame is taken: the first call
 * compiles the shader. */
long camera_rgb_prepare(void);

/* Record the conversion of `yuyv`, 2 * width * height bytes from
 * camera_yuyv_rows(), into `rgb`, a uint8 buffer of [height, width, 3]. The
 * width is even. `limited` is 1 for a frame in limited range and 0 for one in
 * full range. `max_groups` is the most workgroups in x: a frame that needs
 * more is dispatched in rows of them. 0, or -1 with the runtime's failure.
 * Both buffers may be released after it: the batch keeps them. */
long camera_rgb_dispatch(gpu_core_buffer *yuyv, gpu_core_buffer *rgb,
                         uint32_t width, uint32_t height, uint32_t limited, int64_t max_groups);

/* Give the pipeline back (gpu_cam_shutdown()). */
void camera_rgb_release(void);

#endif
