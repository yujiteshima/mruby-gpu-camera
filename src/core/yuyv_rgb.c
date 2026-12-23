/* yuyv_rgb.c -- see yuyv_rgb.h. Core C, without mruby. */
#include "yuyv_rgb.h"
#include "shader/yuyv_to_rgb_spv.h"

/* The shader's local_size_x, and the pixels one invocation handles. */
#define GROUP_SIZE 64u
#define PIXELS_PER_GROUP (GROUP_SIZE * 4u)

/* The shader's push constants. */
typedef struct {
  uint32_t pixels;    /* of the frame */
  uint32_t row;       /* invocations in one row of the dispatch */
  uint32_t limited;   /* 0: the frame is in full range, 1: in limited range */
} rgb_push;

/* Held from one read to the next, so that the runtime keeps the pipeline and
 * does not compile the shader again. */
static gpu_core_pipeline *rgb_pipe;

/* The runtime is asked for the pipeline on every read, and not only when
 * rgb_pipe is NULL. It caches pipelines by their code, so while rgb_pipe is
 * held it answers with the same one, in about 10 us on an Apple M6. And
 * after gpu_core_shutdown() rgb_pipe is a handle of a device that is gone,
 * which nothing in gpu_core.h can tell from a good one, but the runtime's
 * cache is empty then, so it makes the pipeline for the new device. */
long camera_rgb_prepare(void) {
  gpu_core_pipeline *pipe = gpu_core_pipeline_create(camera_yuyv_to_rgb_spv, sizeof(camera_yuyv_to_rgb_spv),
                                                     2, sizeof(rgb_push), 0, "yuyv_to_rgb");
  if (!pipe) return -1;
  gpu_core_pipeline_release(rgb_pipe);   /* after the new handle, or the pipeline would go; NULL is ignored */
  rgb_pipe = pipe;
  return 0;
}

long camera_rgb_dispatch(gpu_core_buffer *yuyv, gpu_core_buffer *rgb,
                         uint32_t width, uint32_t height, uint32_t limited, int64_t max_groups) {
  /* At most 2^28 pixels (GPU_CAM_MAX_EXTENT squared). */
  const uint32_t pixels = width * height;
  const uint32_t groups = (pixels + PIXELS_PER_GROUP - 1) / PIXELS_PER_GROUP;

  /* As few rows as hold every group in at most max_groups columns, and then
   * as few columns as that many rows need. */
  const uint32_t most = max_groups < (int64_t)groups ? (uint32_t)max_groups : groups;
  const uint32_t rows = (groups + most - 1) / most;
  const uint32_t columns = (groups + rows - 1) / rows;

  const rgb_push push = { pixels, columns * GROUP_SIZE, limited };
  gpu_core_buffer *buffers[2] = { yuyv, rgb };
  const gpu_core_dispatch_desc d = {
    .pipeline = rgb_pipe,
    .buffers = buffers, .buffer_count = 2,
    .push_constants = &push, .push_constant_size = sizeof(push),
    .groups = { columns, rows },
    .label = "yuyv_to_rgb",
  };
  return gpu_core_dispatch(&d);
}

void camera_rgb_release(void) {
  gpu_core_pipeline_release(rgb_pipe);   /* NULL is ignored */
  rgb_pipe = NULL;
}
