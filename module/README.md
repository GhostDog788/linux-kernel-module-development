# module/ — your kernel module goes here

This directory is the lab's only slot for the kernel module being built and
debugged. The repo is otherwise generic — it does not know your module's
name, source layout, or what it does.

## Contract

Drop a standard out-of-tree Linux kernel module project here. The lab
expects:

- **`module/Makefile`** (or `module/Kbuild`) following standard Kbuild
  conventions for out-of-tree modules:

  ```makefile
  obj-m += my_module.o
  my_module-y := src/main.o src/util.o
  ccflags-y := -I$(src)/include -g -DDEBUG
  ```

  See `examples/chuck_norise/Makefile` for the canonical shape, including
  the optional `ifndef KERNELRELEASE` wrapper that lets the same file be
  driven by `make` directly.

- **Sources anywhere you like.** The lab does not impose a `src/` or
  `include/` layout — your Makefile's `*-y` line picks the source files
  and `ccflags-y` picks the include paths.

- **Exactly one `obj-m` entry per build.** The lab discovers the module
  name from the produced `<name>.ko`, so you don't declare it anywhere
  else.

- **Optionally a `debug_delay_ms` module parameter** that sleeps in
  `module_init` so the host has time to attach GDB before init runs.
  Declared as:

  ```c
  static unsigned int debug_delay_ms = 5000;
  module_param(debug_delay_ms, uint, 0644);
  ```

  When declared, scripts/04 passes `DEBUG_LOAD_DELAY_MS` from
  `lab.local.env` to `insmod`. When not declared, the module loads
  without it.

That's the entire contract. The lab handles per-target staging, DWARF
path rewriting, uploading, loading, and symbol discovery on the target.

## Try the example

```bash
cp -r examples/chuck_norise/. module/
```

Then build and debug as in the top-level `README.md`.

## Replacing the example with your own module

Delete everything under `module/` except this README (or replace this
README too — the lab does not depend on it). Drop your project in. Edit
your `Makefile` to set `obj-m`, `<name>-y`, and `ccflags-y`. Rebuild.
