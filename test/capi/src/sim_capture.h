/* sim_capture.h -- the names of the second build of the capture code and of
 * the camera class, the one over the simulated driver. Included before the
 * camera gem's sources, so that this build does not collide with the real one
 * that mruby-gpu-camera itself provides.
 */
#ifndef MRUBY_GPU_CAMERA_SIM_CAPTURE_H
#define MRUBY_GPU_CAMERA_SIM_CAPTURE_H

#define CAMERA_V4L2_SIMULATED 1

#define camera_v4l2_open    sim_camera_v4l2_open
#define camera_v4l2_capture sim_camera_v4l2_capture
#define camera_v4l2_release sim_camera_v4l2_release
#define camera_v4l2_close   sim_camera_v4l2_close

/* The same for src/core/frame_time.c (sim_frame_time.c), whose clock is
 * then the simulated one. */
#define camera_time_now     sim_camera_time_now
#define camera_time_from_us sim_camera_time_from_us
#define camera_timeline_set sim_camera_timeline_set
#define camera_timeline_at  sim_camera_timeline_at
#define camera_timeline_check sim_camera_timeline_check

/* The class is GPUCameraTest::SimCamera, set up by sim_camera_class_init(). */
#define CAMERA_MODULE_NAME "GPUCameraTest"
#define CAMERA_CLASS_NAME  "SimCamera"
#define mrb_mruby_gpu_camera_gem_init  sim_camera_class_init
#define mrb_mruby_gpu_camera_gem_final sim_camera_class_final

#endif
