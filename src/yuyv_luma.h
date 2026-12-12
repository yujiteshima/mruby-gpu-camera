/* yuyv_luma.h -- take the luma (Y) out of YUYV.
 *
 * YUYV (YUY2, V4L2_PIX_FMT_YUYV) packs two pixels into four bytes:
 * Y0 U Y1 V. The luma of pixel x of a row is byte 2 * x of that row.
 */
#ifndef MRUBY_GPU_CAMERA_YUYV_LUMA_H
#define MRUBY_GPU_CAMERA_YUYV_LUMA_H

#include <stddef.h>
#include <stdint.h>

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

/* Copy the luma of `height` rows of `width` pixels from `src` to `dst`.
 * A row of `src` starts every `stride` bytes (at least 2 * width: a driver
 * may pad its rows). `dst` receives width * height bytes, row after row, and
 * is only written, in order, so it may be write-combined memory such as a
 * mapped GPU buffer. */
static inline void
camera_yuyv_luma(const uint8_t *src, size_t stride, uint8_t *dst, size_t width, size_t height)
{
  for (size_t y = 0; y < height; y++) {
    const uint8_t *s = src + y * stride;
    uint8_t *d = dst + y * width;
    size_t x = 0;
#if defined(__ARM_NEON)
    /* 32 bytes in, 16 out: vld2q_u8 puts the even bytes in val[0]. */
    for (; x + 16 <= width; x += 16) {
      vst1q_u8(d + x, vld2q_u8(s + 2 * x).val[0]);
    }
#endif
    for (; x < width; x++) {
      d[x] = s[2 * x];
    }
  }
}

#endif
