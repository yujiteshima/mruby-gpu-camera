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
| `ok, frame = cap.read()`<br>`rgb = cv2.cvtColor(frame, cv2.COLOR_BGR2RGB)`<br>`g = cupy.asarray(rgb)` | `g = cam.read_rgb` | One call. The result is a `GPU::UInt8` of shape `[height, width, 3]`, like the `uint8` array of shape `(height, width, 3)` in Python, in the order R, G, B. OpenCV's `read()` gives B, G, R, and converts in another range: see [Color](#color). |
| `ok` is `False` | `read_gray` and `read_rgb` return `nil`, or raise | `nil` at the end of a file. A device that delivers no frame raises `GPU::Camera::Error`. |
| `cap.set(cv2.CAP_PROP_BUFFERSIZE, 1)` | nothing | Both reads always return the newest frame and drop the ones that queued up before it. If the newest is more than three frame periods old, they wait for the next one. |
| `t = time.clock_gettime(time.CLOCK_MONOTONIC)` just after `cap.read()` | `t = cam.timestamp` | Seconds on `CLOCK_MONOTONIC`. This gem returns the driver's timestamp of the frame, which is earlier than the time of the read by the frame's age. When the driver's timestamp is not on that clock, it returns the clock's reading when the frame was taken from the driver; `cam.timestamp_source` says which (`:driver` or `:host`). |
| `time.clock_gettime(time.CLOCK_MONOTONIC)` | `GPU::Camera.now` | The same clock, read now, to stamp another sensor's samples. |
| `cap = cv2.VideoCapture("video.mp4")` | `cam = GPU::Camera.open_file("frames.yuyv", 640, 480)` | This gem reads raw YUYV only, with the size given by the caller. It decodes no video format. |
| `cap.get(cv2.CAP_PROP_POS_MSEC) / 1000`, for a video file | `cam.timestamp`, with `open_file(..., fps: 30)` | A raw YUYV file has no frame rate of its own, so the caller gives it. Frame n is at `start + n / fps` seconds. |
| `cap.set(cv2.CAP_PROP_POS_FRAMES, 0)` | `cam.rewind` | Files only. |
| `cap.release()` | `cam.close` | |

## Differences to keep in mind

- **The luma is the camera's own Y.** `cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)` computes gray from BGR, which OpenCV first computed from YUYV, so the values differ slightly from the Y bytes that `read_gray` returns unchanged.
- **Each read takes a frame.** In Python, one `cap.read()` gives a frame that `cvtColor` turns into gray and into RGB. `cam.read_gray` and then `cam.read_rgb` return two different frames.
- **`read_rgb` does not wait for the GPU.** The conversion runs with the next operations on the frame, when a value is asked for. CuPy also returns before the GPU has finished.

## Color

`read_rgb` converts the camera's YUYV by BT.601 in full range, and rounds to the nearest integer, a half up ([the formula](../README.md#color)). In NumPy, for a frame `yuyv`, a `uint8` array of shape `(height, width, 2)`:

```python
y = yuyv[:, :, 0].astype(np.int32)
u = np.repeat(yuyv[:, 0::2, 1], 2, axis=1).astype(np.int32) - 128    # two pixels share U and V
v = np.repeat(yuyv[:, 1::2, 1], 2, axis=1).astype(np.int32) - 128
rgb = np.stack([(2000 * y + 2804 * v + 1000) // 2000,
                (1174000 * y - 404016 * u - 838396 * v + 587000) // 1174000,
                (2000 * y + 3544 * u + 1000) // 2000], axis=-1)
rgb = np.clip(rgb, 0, 255).astype(np.uint8)
```

These are the bytes that `read_rgb` returns, for every Y, U and V: all 2^24 were compared. The factors are written as fractions of integers (2804 / 2000 is 1.402), because in floating point a few results that are exactly a half round the other way.

OpenCV has two conversions to compare with. These are the largest differences from `read_rgb` in any of R, G and B, over all 2^24 (OpenCV 5.1.0):

| OpenCV | Largest difference | |
|---|---|---|
| `cv2.cvtColor(np.dstack([y, v, u]), cv2.COLOR_YCrCb2RGB)`, with `y`, `u` and `v` as `uint8`, before 128 is taken off | 1 | Full range, as here. OpenCV's factors have fewer bits. |
| `cv2.cvtColor(yuyv, cv2.COLOR_YUV2RGB_YUYV)` | 31 | Limited range: a Y of 16 is black, and one of 235 is white. `cap.read()` converts a V4L2 camera's YUYV with this one, in the order B, G, R. |

So a program that is ported from `cap.read()` gets flatter colors from `read_rgb` when the camera gives limited range. The README shows [how to stretch them](../README.md#color).
