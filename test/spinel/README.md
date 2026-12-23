# test/spinel: the binding for Spinel

Programs that run the binding for Spinel (`gpu_camera.rb` at the root of the
repository) over the core, with `spin test`. Each `test/*.rb` is one program.
Its output must equal its `test/*.rb.expected`, byte for byte.

| Program | What it runs | mruby too |
|---|---|---|
| `frames_test.rb` | What Example 1 does with a camera: a file of recorded frames opened, read to the end, rewound and read again, as Example 1 reads it in a loop; frames of 640x480, cast to `GPU::SFloat` and cropped as Example 1 crops them, with a checksum of their pixels; the times of `fps:` and `start:`; padded rows; `close`; and a subclass, whose own `initialize` does not run | Yes |
| `errors_test.rb` | Every error that the bindings raise, and those of the core that they pass on: class and message, in the order the checks come. Arguments read as mruby reads a String, an Integer and a Float; sizes, strides and times out of range; files that are missing, of the wrong length, or that shrink while open; closed cameras; objects without a camera (`dup`, `clone`, `allocate`); the same from `read_rgb`, and a `range:` that it does not have, which uses no frame up | Yes |
| `memory_test.rb` | A camera's file, closed by `close` and by the finalizer of a camera that nothing holds; 600 cameras that nothing holds, and 3000 opens that fail, with every file closed after them; 2000 frames from one camera with a collection every 64 frames, each frame checked; 500 color frames, which take a second buffer each; a frame that outlives its camera | Yes |
| `rgb_test.rb` | `read_rgb`, in full and in limited range: colors with known Y, U and V, and every frame compared with the formulas of README.md ("Color"), worked out in the program; sizes whose rows end inside a 32-bit word, padded rows, and 640x480; `read_gray` and `read_rgb` in turn, with the times and the end of the file; the conversion waiting in the batch, and what `GPU.profile` shows of it | Yes |
| `binding_test.rb` | What only the binding for Spinel has: `GPU::CamNative`, `GPU::Camera.wrap`, the finalizer that `#adopt` sets, and `#adopt` refusing an object that has a camera; `gpu_cam_read_rgb_range`, which refuses a range that the core does not have; `gpu_cam_shutdown`, and `read_rgb` after it and after a shutdown of the runtime's core; the checks that the core's open functions make first, called alone | No |
| `stress_test.rb` | A binding that breaks the rule of the core: a camera whose object nothing holds while the core reads from its handle, a frame's luma or its colors. Under the stress switch the core keeps a camera it released, and refuses that handle ("the camera was used after it was released") instead of reading freed memory. The program turns the switch on for itself before the core starts, so it prints the same with `GPU_CORE_GC_STRESS=1` and without | No |

The programs need no camera. Each writes the recordings it reads, most of
them frames of 8x4 and the largest two frames of 640x480, into the directory
it runs in, under a name that starts with `tmp_spinel_`, and deletes them
before it ends. Git ignores such files.

This directory is a spin application, because `spin test` runs the programs
in `test/` of the directory it runs in. Its `spin.toml` names the repository
root as the package `gpu_camera`, so the programs run the core and the
binding of this checkout. spin takes mruby-gpu-runtime from its `main`
branch, as the mruby build does, and mruby-gpu-narray from the branch that
the root's `spin.toml` names. `spin test` writes no `spin.lock` here, and
none is committed: a library leaves the commits of its dependencies to the
application.

## Running them

Build Spinel at the commit that CI uses (`SPINEL_COMMIT` in
`.github/workflows/ci.yml`). Building it needs a Ruby with Prism (3.4 or later):

```sh
git clone https://github.com/matz/spinel.git
cd spinel && git checkout <SPINEL_COMMIT> && make deps && make && make install PREFIX=$HOME/spinel
```

Then, from this directory:

```sh
export PATH=$HOME/spinel/bin:$PATH
export XDG_CACHE_HOME=$PWD/.cache    # spin's caches, kept apart from other checkouts
spin test                            # 6/6 passed
```

On macOS with Homebrew's Vulkan loader, add
`CPATH=/opt/homebrew/include LIBRARY_PATH=/opt/homebrew/lib`. On Linux, the
Vulkan loader's development files (`libvulkan-dev`).

spin keeps the cores it compiled, and the packages it fetched, under
`XDG_CACHE_HOME`, by package and version. Another checkout of this gem at
version 0.2.0 shares them unless it sets its own `XDG_CACHE_HOME`, as above
and in CI.

A program that changes what it prints needs its `.expected` written again.
`spin test --regen` cannot do it, because it runs the programs under CRuby,
which has no binding. Run the built program instead, and read the difference
before you commit it:

```sh
spin test frames_test.rb; ./build/test/frames_test > test/frames_test.rb.expected 2>&1
```

## With the stress switch

CI runs the programs once more with `GPU_CORE_GC_STRESS=1`. mruby-gpu-runtime's
core then also collects before every creation of a buffer, and every read
makes one, or two in color. A binding that leaves a camera or a frame in use
unreachable fails at once:

```sh
GPU_CORE_GC_STRESS=1 spin test    # 6/6 passed
```

`spin test` builds nothing again here (it says "cached"), but it runs every
program. Every program prints the same with the switch, and none skips itself.

## Both forms

The programs marked "mruby too" use only what both forms have, and start
with `require "gpu_camera" if RUBY_ENGINE == "spinel"`, so mruby runs them as
they are and must print the same bytes. Use an mruby built with this gem, as
CI builds it, with the default gembox, and run the programs from the root of
the repository:

```sh
for t in frames_test errors_test memory_test rgb_test; do
  <mruby build>/bin/mruby test/spinel/test/$t.rb | diff test/spinel/test/$t.rb.expected -
done
```

CI does this in this gem's own suite (`TWIN_TESTS`), with mruby 3.4.0 and
4.0.0, and once more with `GPU_CORE_GC_STRESS=1`. It fails if mruby ends a
program with a status other than 0. A program cannot skip itself under mruby,
whose default gembox has no `exit`: with the switch it prints its
`.expected` there too.

## Without spin, on a machine without Spinel

`spin pack` writes a directory that builds a program from C alone, with a C
compiler and `make`. Run the `spin` of Spinel's build tree, `bin/spin` in the
clone: the tree that `make install` writes has no C sources of Spinel's
runtime, and `spin pack` stops there with "no runtime sources". It packs
`bin/*.rb`, not tests, so copy the program first. Give it a directory
outside this repository with `--out`: a pack gets a copy of every header
under the package root, which is the repository, so a pack written into
`build/pack/` would go into each pack made after it.

```sh
mkdir -p bin && cp test/frames_test.rb bin/
<the clone of spinel>/bin/spin pack frames_test --out ~/packs/frames_test
cd ~/packs/frames_test && make && ./frames_test
```

Git ignores `bin/`, `build/` and `.cache/` here. Never commit a pack.

## Under AddressSanitizer

A pack builds under AddressSanitizer with clang when `make` gets the pack's
own `CFLAGS` and the sanitizer's, which the link takes too. Check the heap
only: Spinel keeps values on its own stacks, and reads the byte before every
String, a literal too, for a mark that heap Strings carry, so the checks of
the stack and of globals stop it at once (`global-buffer-overflow` in
`sp_str_has_hdr`).

```sh
cd ~/packs/frames_test && make CFLAGS="-O2 -g -ffp-contract=off -falign-functions=64 \
  -falign-loops=64 -DSP_INT_OVERFLOW_MODE_RAISE -Ilib -Ilib/regexp -Ilib/regexp/shim \
  -fsanitize=address -mllvm -asan-stack=0 -mllvm -asan-globals=0"
./frames_test && GPU_CORE_GC_STRESS=1 ./frames_test
```

## Rules for the programs

- Print nothing that depends on the machine or on a collector: device names,
  memory in bytes, counts that a collector decides, whether a camera that
  nothing holds has been collected before `GC.start`. `memory_test.rb` prints
  whether a count stays under a bound, or whether every file is closed, not
  the count.
- Print nothing that differs by system rather than by form: the message of a
  device that cannot be opened (V4L2 on Linux, none elsewhere; print the
  class), and a NaN in a message of the core, which C prints as `nan` or
  `-nan`.
- Print no Float: `Float#to_s` differs between Spinel and mruby. A timestamp
  is printed as whole milliseconds, `(t * 1000).round`, and a frame cast to
  `GPU::SFloat` as Integers.
- Print through `puts`, not `p`: mruby 3.4 buffers `p` apart from `puts`, and
  in a file their lines come out of order.
- Do not print the value of every block in one helper. Spinel inlines a
  method that yields at each call, and gives the value of `yield` one type
  for all the calls: with many blocks of different classes it becomes a
  boxed value, and in a few of the copies Spinel stores an unboxed String in
  it, which does not compile ("assigning to 'sp_RbVal' from incompatible type
  'const char *'"). `errors_test.rb` hit it at about 90 calls, though each
  part of it compiled alone. So each block prints its own value,
  `check { puts(x.inspect) }`, and a block that must raise goes to `raises`,
  which drops its value. This is Spinel's (at `SPINEL_COMMIT`), not the
  binding's.
- Give a call too many arguments only when the others are good. mruby 3.4.0
  converts the arguments before it counts them, so a bad path among too many
  arguments raises its TypeError there; mruby 4.0.0 and the binding for
  Spinel count first. Too few arguments, and an unknown keyword, are refused
  by each form itself, before the binding runs, with its own message
  (README.md, "The Spinel form"): no program has them.
- A String literal is frozen in Spinel. A program that builds the bytes of a
  recording starts from `String.new`.
- `GPU::CamNative` is spelled out. Spinel does not follow a constant that
  names a module (`N = GPU::CamNative`) to its functions or its constants.
- A program prints the same with `GPU_CORE_GC_STRESS=1`, or skips itself then
  with exit status 77 and a reason that names `GPU_CORE_GC_STRESS`. None does
  today.
