# Regenerate the embedded SPIR-V after editing a shader:  make -C shader
#
# Each shader/<name>.comp becomes src/core/shader/<name>_spv.h, the C array
# camera_<name>_spv, which src/core/yuyv_rgb.c builds into the binary. The
# headers are committed, so building the gem needs no glslang. Commit a .comp
# and its header together.
#
# Use glslang 16.6.0, the GLSLANG_VERSION of .github/workflows/ci.yml. CI makes
# the headers again with that version and fails if they differ from the commit.
GLSLANG ?= glslangValidator

all: $(patsubst %.comp,../src/core/shader/%_spv.h,$(wildcard *.comp))

../src/core/shader/%_spv.h: %.comp
	@mkdir -p $(@D)
	$(GLSLANG) -V --vn camera_$*_spv $< -o $@

.PHONY: all
