# `mruby/mgem-list` entry

`mruby-gpu-camera` is registered in [`mruby/mgem-list`](https://github.com/mruby/mgem-list) via [`mruby/mgem-list#585`](https://github.com/mruby/mgem-list/pull/585) (tag `v0.2.0` is pushed).

This document is kept for reference rather than as a top-level `.gem` file so it does not clutter `spin pack` copies or the repository root.

## `mruby-gpu-camera.gem`

```yaml
name: mruby-gpu-camera
description: Camera frames as GPU arrays for mruby (V4L2 capture, YUYV luma and GPU RGB as GPU::UInt8)
author: Yuji Teshima
website: https://github.com/yujiteshima/mruby-gpu-camera
protocol: git
repository: https://github.com/yujiteshima/mruby-gpu-camera.git
branch: main
dependencies:
  - mruby-gpu-narray
license: MIT
```

Notes:

- `description` omits `: ` so the unquoted YAML scalar passes `YAML.load_file` in `mruby/mgem-list`'s `.check.rb` cleanly.
- `dependencies` currently lists only `mruby-gpu-narray`, matching `mruby-gpu-kernel.gem`. `mruby-gpu-runtime` is also registered in `mruby/mgem-list` via [`mruby/mgem-list#583`](https://github.com/mruby/mgem-list/pull/583), and `mrbgem.rake` resolves both `mruby-gpu-runtime` and `mruby-gpu-narray` from `mgem-list` unless overridden in `build_config.rb`.
