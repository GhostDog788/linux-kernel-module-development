MODULE_NAME := hello
HOST_KERNEL := $(shell uname -r)
CURRENT_CACHE := $(CURDIR)/.kernel-cache/current
CURRENT_TARGET := $(shell if [ -e "$(CURRENT_CACHE)" ]; then basename "$$(readlink -f "$(CURRENT_CACHE)")"; else printf local; fi)
CURRENT_KERNEL := $(shell if [ -f "$(CURRENT_CACHE)/kernel.release" ]; then cat "$(CURRENT_CACHE)/kernel.release"; else printf '$(HOST_KERNEL)'; fi)

KDIR ?= $(if $(wildcard $(CURRENT_CACHE)/build),$(CURRENT_CACHE)/build,/lib/modules/$(HOST_KERNEL)/build)
BUILD_ID ?= $(CURRENT_TARGET)/$(CURRENT_KERNEL)
BUILD_ROOT ?= $(CURDIR)/build
INTERMEDIATE_DIR ?= $(BUILD_ROOT)/intermediate/$(BUILD_ID)
ARTIFACT_DIR ?= $(BUILD_ROOT)/artifacts/$(BUILD_ID)
MODULE_DIR ?= $(CURDIR)/module

.PHONY: all modules prepare-build clean

all: modules

modules: prepare-build
	$(MAKE) -C "$(KDIR)" M="$(INTERMEDIATE_DIR)" MODULE_REAL_DIR="$(MODULE_DIR)" modules
	mkdir -p "$(ARTIFACT_DIR)"
	mv "$(INTERMEDIATE_DIR)/$(MODULE_NAME).ko" "$(ARTIFACT_DIR)/$(MODULE_NAME).ko"
	@echo "built $(ARTIFACT_DIR)/$(MODULE_NAME).ko"

prepare-build:
	mkdir -p "$(INTERMEDIATE_DIR)"
	if [ -L "$(INTERMEDIATE_DIR)/src" ]; then rm -f "$(INTERMEDIATE_DIR)/src"; fi
	mkdir -p "$(INTERMEDIATE_DIR)/src"
	ln -sfn "$(MODULE_DIR)/src/hello.c" "$(INTERMEDIATE_DIR)/src/hello.c"
	ln -sfn "$(MODULE_DIR)/src/chuck_device.c" "$(INTERMEDIATE_DIR)/src/chuck_device.c"
	ln -sfn "$(MODULE_DIR)/src/chuck_message.c" "$(INTERMEDIATE_DIR)/src/chuck_message.c"
	if [ -L "$(INTERMEDIATE_DIR)/include" ]; then rm -f "$(INTERMEDIATE_DIR)/include"; fi
	mkdir -p "$(INTERMEDIATE_DIR)/include"
	ln -sfn "$(MODULE_DIR)/include/chuck_device.h" "$(INTERMEDIATE_DIR)/include/chuck_device.h"
	ln -sfn "$(MODULE_DIR)/include/chuck_message.h" "$(INTERMEDIATE_DIR)/include/chuck_message.h"
	ln -sfn "$(MODULE_DIR)/Kbuild" "$(INTERMEDIATE_DIR)/Kbuild"

clean:
	if [ -d "$(INTERMEDIATE_DIR)" ] && [ -e "$(INTERMEDIATE_DIR)/Kbuild" ]; then \
		$(MAKE) -C "$(KDIR)" M="$(INTERMEDIATE_DIR)" clean; \
	fi
	rm -rf "$(INTERMEDIATE_DIR)" "$(ARTIFACT_DIR)"
