/* sim_frame_time.c -- src/core/frame_time.c of the camera gem, built over the
 * simulated clock. The source is the gem's own, unchanged: clock_gettime() is
 * redirected (sim_videodev2.h) and the functions renamed (sim_capture.h). So
 * GPUCameraTest::SimCamera.now reads the clock that the simulated driver
 * stamps its buffers with, and `now - timestamp` is a frame's age there as it
 * is with a camera.
 */
#include "sim_capture.h"
#include "frame_time.c"
