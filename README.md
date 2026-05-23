# Linux Kernel Module Debug Lab — Template

A reusable development and source-debugging setup for out-of-tree Linux kernel
modules. The repo is generic: drop your module project under `module/`, point
the lab at a target VM, and source-debug from VS Code or `gdb -tui`.

A worked example lives under `examples/chuck_norise/` — a tiny multi-file
char device. Copy it into `module/` to run the full flow end-to-end without
writing any module code first.

## What This Template Gives You

- A per-target, out-of-tree build that stages your module/ tree into
  `build/intermediate/<target>/<kernel>/` and writes the final `.ko` under
  `build/artifacts/<target>/<kernel>/`.
- DWARF path rewriting (`-ffile-prefix-map`) injected via `KCFLAGS`, so
  breakpoints set in your IDE bind to the real files under `module/` and
  not to the staged copies.
- Provisioning, header sync, build, deploy, load, and symbol discovery
  driven from four numbered scripts plus the VS Code task/launch wiring
  that calls them.
- Support for two debug methods against the same target — in-kernel KGDB
  over serial (`kgdb`) and a hypervisor GDB stub (`qemu`, also covers
  VMware's `debugStub.listen.guest64`).

## Machine Model

The lab uses two kinds of machines:

1. A Debian-based development host.
   This can be Debian, Ubuntu Desktop, Ubuntu under WSL, or another
   Debian-based distro. The scripts assume `apt`/`apt-get`, `bash`, `ssh`,
   `scp`, `rsync`, `make`, and standard GNU userland tools.

2. A target VM.
   The target is where the module is loaded and tested. Communication with
   the target is over SSH. For now, the supported target OS is Ubuntu — add
   a target OS backend in the scripts to support another distro.

## The module/ Contract

`module/` is the single slot for your module project. The lab is otherwise
generic — it does not know your module's name, source layout, or behavior.

The build pipeline expects:

- `module/Makefile` (or `module/Kbuild`) following standard out-of-tree
  Kbuild conventions:

  ```makefile
  obj-m += my_module.o
  my_module-y := src/main.o src/util.o
  ccflags-y := -I$(src)/include -g -DDEBUG
  ```

  See `examples/chuck_norise/Makefile` for the canonical shape, including
  the optional `ifndef KERNELRELEASE` wrapper that also lets you run plain
  `make` directly in `module/`.

- Exactly one `obj-m` entry per build. The artifact name becomes
  `<name>.ko`. The lab discovers the module name from the produced `.ko`,
  so you do not declare it anywhere else.

- Optional: a `debug_delay_ms` module parameter that sleeps in `module_init`
  before doing anything observable. The lab passes the value from
  `DEBUG_LOAD_DELAY_MS` (default 5000 ms) to `insmod`. Modules without the
  parameter are loaded plainly.

You decide everything else: source layout, header layout, license, exported
symbols.

## Try The Example Module

```bash
cp -r examples/chuck_norise/. module/
```

Then run the lab flow described below.

## Debug Methods

This repo supports two debug methods. Provisioning (script 01) and the
deploy step (script 04) both take a `<kgdb|qemu>` argument so you can switch
between them per run.

- **`kgdb`** — in-kernel KGDB talking over the guest's serial port. The
  provisioning step adds `kgdboc=ttyS*,115200` and `sysrq_always_enabled=1`
  to the guest's kernel command line. To halt the running kernel into GDB,
  run `echo g | sudo tee /proc/sysrq-trigger` on the target. Useful when
  you cannot change the hypervisor's command line, e.g. VMware running as
  your only option.

- **`qemu`** — QEMU's built-in gdbstub (`-gdb tcp::PORT` or `-s`). No KGDB
  in the guest is required; the hypervisor halts the vCPU directly.
  VMware's `debugStub.listen.guest64` is the same shape and slots into this
  method too. Connecting GDB to the stub halts the vCPU; set breakpoints,
  then `continue`.

Neither method assumes the module calls `kgdb_breakpoint()` on insmod. In
both methods you break manually after the deploy step finishes. The lab's
convention is for the module to sleep `debug_delay_ms` (default 5000 ms) at
the start of init so you have a window to break before init runs and so the
host has time to read `/sys/module/<name>/sections/*`.

## Configure The Lab

Copy the example environment file and edit it for your machines:

```bash
cp lab.example.env lab.local.env
```

Targets are data, not variable prefixes. Add profile names to `TARGETS`,
then fill the `TARGET_*` maps with entries keyed by that profile name:

```bash
TARGETS=(desktop server)

declare -A TARGET_OS=(
  [desktop]=ubuntu
  [server]=ubuntu
)

declare -A TARGET_SSH_HOST=(
  [desktop]=ubuntu-desktop.local
  [server]=ubuntu-server.local
)
```

Target names may contain letters, numbers, `_`, or `-`. A target named
`ubuntu-server` is configured with map keys like `[ubuntu-server]=...`.

Endpoints are split per debug method. Fill the one(s) you intend to use:

```bash
declare -A TARGET_DEBUG_ENDPOINT_KGDB=(
  [server]=127.0.0.1:5520
)

declare -A TARGET_DEBUG_ENDPOINT_QEMU=(
  [server]=127.0.0.1:1234
)
```

Either map may be left empty per target. Script 04 errors clearly if the
endpoint for the method you picked is missing.

The VS Code task pickers prompt for target name as free text, so adding a
target is just an edit to `lab.local.env` — no other edits required for
VS Code to pick it up.

## Prepare A Target

Provisioning is target-side setup. It currently supports Ubuntu targets and
takes the debug method as a second argument.

```bash
./scripts/01-provision-target.sh server kgdb     # KGDB path
./scripts/01-provision-target.sh server qemu     # QEMU stub path
```

Both modes install the running target kernel's headers and `rsync`, and add
`nokaslr` to the kernel command line so vmlinux symbols line up with running
addresses. `kgdb` mode additionally adds:

```text
kgdboc=ttyS0,115200 sysrq_always_enabled=1
```

Reboot the target VM after provisioning.

For source debugging with full kernel symbols *and the ability to step into
kernel code* (not just disassembly), provision with debug symbols:

```bash
./scripts/01-provision-target.sh server qemu --debug-symbols
```

`--debug-symbols` installs both the matching `vmlinux` debug image and the
`linux-source-<X>` package, then extracts the source tarball in place under
`/usr/src/`. Script 02 then syncs both alongside the headers.

Sync the target kernel headers, build tree, `vmlinux`, and kernel source
into the development host (script 02 is the same regardless of debug method):

```bash
./scripts/02-setup-host-build.sh server
```

After sync, `.kernel-cache/<target>/source` is a symlink to the synced
kernel source tree (or absent if the source wasn't installed on the target).
Script 04 picks it up automatically.

## Build

In VS Code, press `Ctrl+Shift+B`. The default `Kernel: Build` task prompts
for `kernelTarget` and runs:

```bash
./scripts/03-build-module.sh <target>
```

The module is written to:

```text
build/artifacts/<target>/<kernel>/<your_module>.ko
```

Build intermediates are kept under:

```text
build/intermediate/<target>/<kernel>/
```

Running plain `make` at the repo root uses `.kernel-cache/current` when it
exists, otherwise the host kernel. The setup script updates that link to
the most recently synced target.

## Debug From VS Code

The VS Code debug tasks share two inputs: `kernelTarget` (free-text prompt)
and `debugMethod` (kgdb|qemu).

1. Select `Kernel: Cppdbg Debug` (or `Kernel: Native Debug`).
2. Press F5.
3. VS Code runs the `Kernel: Deploy Debug` prelaunch task.
4. The task prompts for `kernelTarget` and `debugMethod`.
5. `scripts/04-deploy-debug-vscode.sh <target> <method>` uploads and loads
   your module, prepares module symbols, and writes the current GDB files
   under `.gdb/`.
6. VS Code starts GDB and sources `.gdb/current-debug.gdb`.

The generated GDB script sets the kernel architecture to `i386:x86-64`,
loads the target `vmlinux`, adds module symbols from
`/sys/module/<name>/sections/*`, and maps staged Kbuild paths back to the
real files under `module/`.

## Stepping Into Kernel Code

With both `vmlinux` debug symbols and the kernel source tree synced (i.e.
script 01 was run with `--debug-symbols` and script 02 has picked up the
extracted source under `/usr/src/linux-source-*`), GDB can show kernel
source on step-into instead of just disassembly.

Script 04 discovers Ubuntu's build-time source prefix by asking `addr2line`
where `start_kernel` lives in `vmlinux` — the path is always
`<build-prefix>/init/main.c`, so the prefix is whatever comes before the
known suffix. It then emits:

```text
set substitute-path <build-prefix> <local-source-root>
directory <local-source-root>
```

into the generated `.gdb` file, where `<local-source-root>` is
`.kernel-cache/<target>/source`. GDB transparently remaps any DWARF source
references in `vmlinux` to your local copy.

If the kernel source wasn't installed on the target, script 04 prints a
note and skips the substitute-path — module debugging still works, but
stepping into kernel functions shows disassembly.

## Debug Endpoint Options

GDB only needs an endpoint in this form:

```text
<ip-address>:<port>
```

Put that value in `TARGET_DEBUG_ENDPOINT_KGDB` or `TARGET_DEBUG_ENDPOINT_QEMU`
in `lab.local.env`, depending on the method you want to use.

### QEMU gdbstub

Launch QEMU with the built-in stub exposed on a TCP port, e.g.:

```text
qemu-system-x86_64 ... -gdb tcp::1234
```

(Use `-S` if you want the vCPU paused at boot. Without `-S`, the guest runs
until GDB connects and halts it.)

```bash
declare -A TARGET_DEBUG_ENDPOINT_QEMU=(
  [server]=127.0.0.1:1234
)
```

### VMware Debug Stub

Power off the VM, open the target VM's `.vmx` file, and add:

```text
debugStub.listen.guest64 = "TRUE"
debugStub.port.guest64 = "8864"
debugStub.listen.guest64.remote = "TRUE"
debugStub.hideBreakpoints = "FALSE"
```

Start the VM after saving the `.vmx` file. The VMware stub is the same shape
as QEMU's gdbstub — use the `qemu` debug method:

```bash
declare -A TARGET_DEBUG_ENDPOINT_QEMU=(
  [server]=127.0.0.1:8864
)
```

### KGDB Over Serial → TCP

Use this path if you want Linux KGDB over a virtual serial port:

```text
VS Code -> GDB -> TCP port -> serial bridge -> guest /dev/ttyS0 -> Ubuntu KGDB
```

How you build the bridge depends on the hypervisor:

- **QEMU:** `-serial tcp:127.0.0.1:5520,server,nowait`
- **VMware Workstation:** named pipe + `host/bridge-kgdb.ps1`. Configure a
  serial port with `Use named pipe`, `This end is the server`, `The other
  end is an application`, `Connect at power on`. Then run the bridge
  script on the Windows host:

  ```powershell
  .\host\bridge-kgdb.ps1 -PipeName kgdb-server -Port 5520
  ```

Provision the target with the `kgdb` method and set the matching endpoint:

```bash
./scripts/01-provision-target.sh server kgdb

declare -A TARGET_DEBUG_ENDPOINT_KGDB=(
  [server]=127.0.0.1:5520
)

declare -A TARGET_KGDB_TTY=(
  [server]=ttyS0
)

declare -A TARGET_KGDB_BAUD=(
  [server]=115200
)
```

The TTY and baud rate must match the boot arguments added by provisioning.

## Verify The Debug Endpoint

From the development host, check the endpoint before launching GDB:

```bash
nc -vz 127.0.0.1 1234
```

If the hypervisor host can connect but the development host cannot, use an
address for the hypervisor host that the development host can reach instead
of `127.0.0.1`. On WSL, the Windows host address is often listed as the
resolver:

```bash
grep nameserver /etc/resolv.conf
```

After changing `lab.local.env`, run F5 again so script 04 regenerates the
GDB files under `.gdb/`.

## Troubleshooting

If a script says `sshpass` is missing and you use SSH passwords, install it
on the development host:

```bash
sudo apt-get install -y sshpass
```

Leave `TARGET_SUDO_PASS[target]` empty when the sudo password is the same
as the SSH password.

If F5 fails with `target remote ... Connection timed out`, the endpoint in
`.gdb/current-debug.gdb` is not reachable from the development host. Check
`TARGET_DEBUG_ENDPOINT_KGDB[target]` or `TARGET_DEBUG_ENDPOINT_QEMU[target]`
(depending on the method you picked) and verify that your endpoint provider
is listening.

If GDB connects but the module does not load, inspect:

```bash
cat .gdb/<target>-<method>-loader.log
```

If breakpoints bind to files under `build/intermediate/...`, regenerate the
GDB files by pressing F5 again. The generated script maps those staged paths
back to `module/` with `set substitute-path`.

## VS Code Include Errors

The C/C++ extension reads `.vscode/c_cpp_properties.json`. It expects target
kernel headers under `.kernel-cache/<target>/build`, which are created by:

```bash
./scripts/02-setup-host-build.sh <target>
```

Before that sync runs, VS Code can show include squiggles for kernel
headers such as `linux/module.h` or `linux/fs.h`. If the squiggles remain
after syncing headers, run `C/C++: Reset IntelliSense Database` from the
command palette.

`KBUILD_MODNAME` is set to a placeholder (`"kmod"`) in the IntelliSense
defines. The actual value at compile time is your real module name; the
placeholder is only there so the C/C++ extension can resolve macros that
reference it.

## Repository Layout

```text
module/                            # your module project lives here
examples/chuck_norise/             # worked example you can copy into module/
scripts/01-provision-target.sh     # target-side: headers, grub args
scripts/02-setup-host-build.sh     # host-side: sync headers + vmlinux
scripts/03-build-module.sh         # host-side: build via Kbuild
scripts/04-deploy-debug-vscode.sh  # host-side: upload, insmod, gen .gdb
scripts/lib/common.sh              # shared bash helpers
host/bridge-kgdb.ps1               # Windows-side KGDB serial-to-TCP bridge
host/restore-snapshot.ps1          # Windows-side VMware snapshot helper
Makefile                           # generic out-of-tree wrapper
lab.example.env                    # copy to lab.local.env and edit
.vscode/                           # tasks, launch, IntelliSense
```

The top-level scripts and `Makefile` are the lab's tooling — generic across
modules. The optional PowerShell scripts under `host/` are helpers for
VMware Workstation on Windows.
