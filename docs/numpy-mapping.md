# From Python to mruby-gpu-camera

NumPy and CuPy have no camera API. In Python a frame usually comes from OpenCV's `cv2.VideoCapture`, as a NumPy array, and is then moved to the GPU. This table lists the OpenCV calls next to this gem's.

| Python | mruby-gpu-camera | Notes |
|---|---|---|
| `cap = cv2.VideoCapture("/dev/video0", cv2.CAP_V4L2)` | `cam = GPU::Camera.open("/dev/video0", 640, 480)` | The size is given when the device is opened. The device is named by its path, not by an index. |
| `cap.set(cv2.CAP_PROP_FRAME_WIDTH, 640)`<br>`cap.set(cv2.CAP_PROP_FRAME_HEIGHT, 480)` | the `width` and `height` of `open` | In both, the driver may choose another size. |
| `cap.set(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*"YUYV"))` | nothing | This gem always asks for YUYV, and `open` raises if the device does not give it. |
| `cap.get(cv2.CAP_PROP_FRAME_WIDTH)`<br>`cap.get(cv2.CAP_PROP_FRAME_HEIGHT)` | `cam.width`<br>`cam.height` | The size the driver chose. |
| `cap.isOpened()` | `!cam.closed?` | `open` raises `GPU::Camera::Error` when it fails; OpenCV returns a capture that is not opened. |
| `ok, frame = cap.read()`<br>`gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)`<br>`g = cupy.asarray(gray)` | `g = cam.read_gray` | One call. The result is a `GPU::UInt8` of shape `[height, width]`, like the `uint8` array of shape `(height, width)` in Python, and it is already on the GPU. |
| `ok` is `False` | `read_gray` returns `nil`, or raises | `nil` at the end of a file. A device that delivers no frame raises `GPU::Camera::Error`. |
| `cap.set(cv2.CAP_PROP_BUFFERSIZE, 1)` | nothing | `read_gray` always returns the newest frame and drops the ones that queued up before it. If the newest is more than three frame periods old, it waits for the next one. |
| `cap = cv2.VideoCapture("video.mp4")` | `cam = GPU::Camera.open_file("frames.yuyv", 640, 480)` | This gem reads raw YUYV only, with the size given by the caller. It decodes no video format. |
| `cap.set(cv2.CAP_PROP_POS_FRAMES, 0)` | `cam.rewind` | Files only. |
| `cap.release()` | `cam.close` | |

## Differences to keep in mind

- **The luma is the camera's own Y.** `cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)` computes grey from BGR, which OpenCV first computed from YUYV, so the values differ slightly from the Y bytes that `read_gray` returns unchanged.
- **No colour yet.** OpenCV's `read()` returns a BGR image of shape `(height, width, 3)`. This gem has no equivalent yet.
