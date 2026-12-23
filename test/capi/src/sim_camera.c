/* sim_camera.c -- src/camera.c of the camera gem, built as
 * GPUCameraTest::SimCamera over the simulated driver, with the gem's core
 * (src/core/gpu_camera_core.c), which camera.c takes in under sim_ names in
 * this build. The source is the gem's own: open, read_gray, read_rgb and
 * close run the same code as GPU::Camera, down to the ioctl calls.
 */
#include "sim_capture.h"
#include "camera.c"
