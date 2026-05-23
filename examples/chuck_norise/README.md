# chuck_norise — example module

A small multi-file char device module used as the worked example for this lab.
Builds as `chuck_norise.ko` and exposes `/dev/chuck_norise`. Reads return the
exact string `chuck norise!` repeated indefinitely, preserving the file offset
for each open file descriptor.

It is intentionally tiny so it stays useful as a template walk-through: an init
that sleeps long enough to give you time to attach GDB, a cdev/class lifecycle
split into its own file, and a separately-testable "produce bytes into a
userspace buffer" routine.

## Use it as a template

The repo's build pipeline operates on whatever lives under `module/` at the
repo root. To try this example end-to-end, copy it into place from the
repo root:

```bash
make use-example NAME=chuck_norise
```

Then run the normal lab flow (`scripts/00-...` through `scripts/04-...`,
or press F5 in VS Code — see the top-level [README](../../README.md) for
the full quickstart). After the module loads on the target VM:

```bash
head -c 10 /dev/chuck_norise   # prints "chuck nori"
```

To see offset-preserving reads from a single open fd:

```bash
exec 9</dev/chuck_norise
dd bs=1 count=3 <&9 2>/dev/null    # chu
dd bs=1 count=5 <&9 2>/dev/null    # ck no
dd bs=1 count=7 <&9 2>/dev/null    # rise!ch
exec 9<&-
```

## What this example demonstrates

- A standard out-of-tree Linux kernel module project layout (`src/`, `include/`,
  `Makefile`).
- A `Makefile` that doubles as a Kbuild fragment and as a standalone wrapper —
  the conventional shape for kernel modules. The lab's outer build invokes it
  the Kbuild way; running `make` in this directory directly invokes the wrapper.
- A module init that sleeps for `debug_delay_ms` (default 5000 ms, exposed as
  a module parameter) before doing anything observable. The delay gives the
  host time to attach GDB and set breakpoints before init runs.
- A `LINUX_VERSION_CODE` shim for the 6.4 `class_create()` signature change,
  as a real-world example of one of the things out-of-tree modules have to
  carry.
