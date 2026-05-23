# Standard out-of-tree Linux kernel module Makefile.
#
# This file is read in two different modes:
#
#  1. As a Kbuild fragment, when the kernel build system pulls it in via
#     `make -C $KDIR M=$THIS_DIR modules`. In that mode KERNELRELEASE is set,
#     so the Kbuild assignments below run and the wrapper recipe is skipped.
#
#  2. As a standalone Makefile, when a developer runs `make` in this directory
#     directly. In that mode KERNELRELEASE is unset, so the wrapper recipe runs
#     and re-invokes mode 1 against the host kernel's build tree.
#
# The lab's outer build (scripts/03-build-module.sh) always drives mode 1
# against a target-specific kernel cache, but mode 2 is useful for ad-hoc
# builds against the host kernel.

obj-m += chuck_norise.o
chuck_norise-y := src/hello.o src/chuck_device.o src/chuck_message.o

ccflags-y := -I$(src)/include -g -DDEBUG

ifndef KERNELRELEASE
KDIR ?= /lib/modules/$(shell uname -r)/build
PWD  := $(CURDIR)

.PHONY: default clean

default:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean
endif
