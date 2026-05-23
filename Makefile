# Top-level wrapper that drives the user's kernel module under module/.
#
# The user's module is built out-of-tree against a target-specific kernel
# header tree cached under .kernel-cache/<target>/. Build artifacts go under
# build/intermediate/<target>/<kernel>/ (Kbuild's M=) and the final .ko is
# moved to build/artifacts/<target>/<kernel>/.
#
# Staging exists for two reasons:
#   1. Per-target out-of-tree artifacts. Building the same module/ tree against
#      multiple target kernels needs separate intermediate dirs.
#   2. DWARF path rewriting. -ffile-prefix-map=$(INTERMEDIATE_DIR)=$(MODULE_DIR)
#      rewrites paths in DWARF debug info (and __FILE__) from the staged
#      intermediate dir back to module/, so IDEs that bind breakpoints by
#      absolute path (VS Code, CLion) match the symtab.
#
# The user's module/Makefile sees only a normal Kbuild invocation rooted at
# the staging directory. KCFLAGS is the kernel build's official escape hatch
# for adding C flags from the outside, so the user's Makefile stays generic.

HOST_KERNEL    := $(shell uname -r)
CURRENT_CACHE  := $(CURDIR)/.kernel-cache/current
CURRENT_TARGET := $(shell if [ -e "$(CURRENT_CACHE)" ]; then basename "$$(readlink -f "$(CURRENT_CACHE)")"; else printf local; fi)
CURRENT_KERNEL := $(shell if [ -f "$(CURRENT_CACHE)/kernel.release" ]; then cat "$(CURRENT_CACHE)/kernel.release"; else printf '$(HOST_KERNEL)'; fi)

KDIR             ?= $(if $(wildcard $(CURRENT_CACHE)/build),$(CURRENT_CACHE)/build,/lib/modules/$(HOST_KERNEL)/build)
BUILD_ID         ?= $(CURRENT_TARGET)/$(CURRENT_KERNEL)
BUILD_ROOT       ?= $(CURDIR)/build
INTERMEDIATE_DIR ?= $(BUILD_ROOT)/intermediate/$(BUILD_ID)
ARTIFACT_DIR     ?= $(BUILD_ROOT)/artifacts/$(BUILD_ID)
MODULE_DIR       ?= $(CURDIR)/module

EXTRA_CCFLAGS  ?= -g -DDEBUG
KCFLAGS_INJECT := -ffile-prefix-map=$(INTERMEDIATE_DIR)=$(MODULE_DIR) $(EXTRA_CCFLAGS)

.PHONY: all modules prepare-build clean help

all: modules

help:
	@echo "Top-level lab Makefile."
	@echo ""
	@echo "Normally invoked by scripts/03-build-module.sh <target>, which sets"
	@echo "KDIR, BUILD_ID, INTERMEDIATE_DIR, and ARTIFACT_DIR to per-target paths."
	@echo ""
	@echo "Targets:"
	@echo "  modules         build module/ against KDIR (default)"
	@echo "  clean           remove intermediate and artifact dirs for BUILD_ID"
	@echo "  prepare-build   stage module/ into INTERMEDIATE_DIR (internal)"
	@echo ""
	@echo "Vars (auto-resolved when .kernel-cache/current points at a target):"
	@echo "  MODULE_DIR        $(MODULE_DIR)"
	@echo "  KDIR              $(KDIR)"
	@echo "  BUILD_ID          $(BUILD_ID)"
	@echo "  INTERMEDIATE_DIR  $(INTERMEDIATE_DIR)"
	@echo "  ARTIFACT_DIR      $(ARTIFACT_DIR)"
	@echo "  EXTRA_CCFLAGS     $(EXTRA_CCFLAGS)  (appended to KCFLAGS)"

modules: prepare-build
	$(MAKE) -C "$(KDIR)" M="$(INTERMEDIATE_DIR)" KCFLAGS="$(KCFLAGS_INJECT)" modules
	@mkdir -p "$(ARTIFACT_DIR)"
	@set -e; \
	kos=$$(find "$(INTERMEDIATE_DIR)" -maxdepth 2 -name '*.ko' -type f); \
	if [ -z "$$kos" ]; then \
		echo "Makefile: no .ko produced under $(INTERMEDIATE_DIR);" >&2; \
		echo "  check the Kbuild output above for compile errors." >&2; \
		exit 1; \
	fi; \
	for ko in $$kos; do \
		name=$$(basename "$$ko"); \
		mv "$$ko" "$(ARTIFACT_DIR)/$$name"; \
		echo "built $(ARTIFACT_DIR)/$$name"; \
	done

# Mirror $(MODULE_DIR) into $(INTERMEDIATE_DIR) as a tree of absolute
# symlinks so Kbuild's `M=` sees the user's sources in a writeable scratch
# dir without polluting module/. `cp -as` is GNU coreutils; it recursively
# creates dirs and symlinks each file. Re-running is idempotent because we
# wipe the symlink scaffolding first.
prepare-build:
	@if [ ! -e "$(MODULE_DIR)/Makefile" ] && [ ! -e "$(MODULE_DIR)/Kbuild" ]; then \
		echo "Makefile: no Makefile or Kbuild under $(MODULE_DIR);" >&2; \
		echo "  drop your kernel module project there (see $(MODULE_DIR)/README.md)" >&2; \
		echo "  or try the example: cp -r examples/chuck_norise/. module/" >&2; \
		exit 1; \
	fi
	@cp --help 2>&1 | grep -q -- '--symbolic-link' || { \
		echo "Makefile: GNU 'cp' (with --symbolic-link, --archive) is required;" >&2; \
		echo "  the lab targets Debian-based hosts. On macOS: brew install coreutils, then re-run with CP=gcp." >&2; \
		exit 1; \
	}
	@mkdir -p "$(INTERMEDIATE_DIR)"
	@find "$(INTERMEDIATE_DIR)" -depth -type l -delete
	@find "$(INTERMEDIATE_DIR)" -depth -type d -empty -not -path "$(INTERMEDIATE_DIR)" -delete
	@cp -as "$(MODULE_DIR)/." "$(INTERMEDIATE_DIR)/"

clean:
	@if [ -d "$(INTERMEDIATE_DIR)" ] && { [ -e "$(INTERMEDIATE_DIR)/Makefile" ] || [ -e "$(INTERMEDIATE_DIR)/Kbuild" ]; }; then \
		$(MAKE) -C "$(KDIR)" M="$(INTERMEDIATE_DIR)" clean || true; \
	fi
	rm -rf "$(INTERMEDIATE_DIR)" "$(ARTIFACT_DIR)"
