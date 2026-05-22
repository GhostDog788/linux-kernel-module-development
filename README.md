# Kernel Module Development Lab

This repo is a development setup for building and debugging Linux kernel
modules against target VMs.

The sample module builds as `hello.ko` and exposes `/dev/chuck_norise`. Reads
repeat the exact string `chuck norise!`, preserving the file offset for each
open file descriptor.

## Machine Model

The lab uses two kinds of machines:

1. A Debian-based development host.
   This can be Debian, Ubuntu Desktop, Ubuntu under WSL, or another
   Debian-based distro. The scripts assume `apt`/`apt-get`, `bash`, `ssh`,
   `scp`, `rsync`, `make`, and standard GNU userland tools.

2. A target VM.
   The target is where the module is loaded and tested. Communication with the
   target is over SSH. For now, the supported target profiles are Ubuntu 24.04
   Desktop (`desktop`) and Ubuntu 24.04 Server (`server`). Other Linux target
   distros can be added later by teaching the provisioning and sync scripts how
   to install headers, find kernel build trees, and configure debugging for that
   distro.

## Debug Methods

This repo supports two debug methods. Provisioning (script 01) and the deploy
step (script 04) both take a `<kgdb|qemu>` argument so you can switch between
them per run.

- **`kgdb`** — in-kernel KGDB talking over the guest's serial port. The
  provisioning step adds `kgdboc=ttyS*,115200` and `sysrq_always_enabled=1` to
  the guest's kernel command line. To halt the running kernel into GDB, run
  `echo g | sudo tee /proc/sysrq-trigger` on the target (or Ctrl+C inside GDB
  if your endpoint supports it). Useful when you cannot easily change the
  hypervisor's command line, e.g. VMware running as your only option.

- **`qemu`** — QEMU's built-in gdbstub (`-gdb tcp::PORT` or `-s`). No KGDB in
  the guest is required; the hypervisor halts the vCPU directly. VMware's
  `debugStub.listen.guest64` is the same shape and slots into this method too.
  Connecting GDB to the stub halts the vCPU; set breakpoints, then `continue`.

The module does **not** call `kgdb_breakpoint()` on insmod. In both methods you
break manually after the deploy step finishes.

## Configure The Lab

Copy the example environment file and edit it for your machines:

```bash
cp lab.example.env lab.local.env
```

Targets are data, not variable prefixes. Add profile names to `TARGETS`, then
fill the `TARGET_*` maps with entries keyed by that profile name:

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

For now, target provisioning and header sync implement `TARGET_OS[...]=ubuntu`.
Adding another target distro should happen by adding a new target OS backend to
the scripts instead of special-casing a profile name.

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

For source debugging with full kernel symbols, provision with debug symbols:

```bash
./scripts/01-provision-target.sh server qemu --debug-symbols
```

Then sync the target kernel headers, build tree, and optional `vmlinux` into
the development host (script 02 is the same regardless of debug method):

```bash
./scripts/02-setup-host-build.sh server
```

## Build

In VS Code, press `Ctrl+Shift+B`. The default `Kernel: Build` task prompts for
`kernelTarget` and runs:

```bash
./scripts/03-build-module.sh <target>
```

The module is written to:

```text
build/artifacts/<target>/<kernel>/hello.ko
```

Build intermediates are kept under:

```text
build/intermediate/<target>/<kernel>/
```

Running plain `make` uses `.kernel-cache/current` when it exists. The setup
script updates that link to the most recently synced target.

## Debug From VS Code

The VS Code debug tasks share two pickers: `kernelTarget` and `debugMethod`.
Both are listed in `.vscode/tasks.json`; keep them in sync with `TARGETS` in
`lab.local.env`.

1. Select `Kernel: Debug`.
2. Press F5.
3. VS Code runs the `Kernel: Deploy Debug` prelaunch task.
4. The task prompts for `kernelTarget` and `debugMethod`.
5. `scripts/04-deploy-debug-vscode.sh <target> <method>` uploads and loads
   `hello.ko`, prepares module symbols, and writes the current GDB files under
   `.gdb/`.
6. VS Code starts GDB and sources `.gdb/current-debug.gdb`.

The generated GDB script sets the kernel architecture to `i386:x86-64`, loads
the target `vmlinux`, adds module symbols from `/sys/module/hello/sections/*`,
and maps staged Kbuild paths back to the real files under `module/`.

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
  serial port with `Use named pipe`, `This end is the server`, `The other end
  is an application`, `Connect at power on`. The repo defaults to
  `\\.\pipe\kgdb-<target>` and bridges it to `127.0.0.1:5520` via the
  PowerShell script.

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
address for the hypervisor host that the development host can reach instead of
`127.0.0.1`. On WSL, the Windows host address is often listed as the resolver:

```bash
grep nameserver /etc/resolv.conf
```

After changing `lab.local.env`, run F5 again so script 04 regenerates the GDB
files under `.gdb/`.

## Test The Module

After loading the module, run this on the target VM:

```bash
head -c 10 /dev/chuck_norise
```

Expected output:

```text
chuck nori
```

Use one open file descriptor to see offset-preserving reads:

```bash
exec 9</dev/chuck_norise
dd bs=1 count=3 <&9 2>/dev/null
dd bs=1 count=5 <&9 2>/dev/null
dd bs=1 count=7 <&9 2>/dev/null
exec 9<&-
```

Expected output chunks are `chu`, `ck no`, and `rise!ch`.

## Troubleshooting

If a script says `sshpass` is missing and you use SSH passwords, install it on
the development host:

```bash
sudo apt-get install -y sshpass
```

Leave `TARGET_SUDO_PASS[target]` empty when the sudo password is the same as
the SSH password.

If F5 fails with `target remote ... Connection timed out`, the endpoint in
`.gdb/current-debug.gdb` is not reachable from the development host. Check
`TARGET_DEBUG_ENDPOINT_KGDB[target]` or `TARGET_DEBUG_ENDPOINT_QEMU[target]`
(depending on the method you picked) and verify that your endpoint provider is
listening.

If GDB connects but the module does not load, inspect:

```bash
cat .gdb/server-qemu-loader.log
```

Use the target- and method-specific log name for your run, for example
`.gdb/desktop-kgdb-loader.log`.

If breakpoints bind to files under `build/intermediate/...`, regenerate the GDB
files by pressing F5 again. The generated script should map those staged paths
back to `module/` with `set substitute-path`.

## VS Code Include Errors

The C/C++ extension reads `.vscode/c_cpp_properties.json`. It expects target
kernel headers under `.kernel-cache/<target>/build`, which are created by:

```bash
./scripts/02-setup-host-build.sh desktop
./scripts/02-setup-host-build.sh server
```

Before that sync runs, VS Code can show include squiggles for kernel headers
such as `linux/module.h` or `linux/fs.h`. If the squiggles remain after syncing
headers, run `C/C++: Reset IntelliSense Database` from the command palette and
select the matching configuration.

## Repository Layout

The module source is under `module/`: C files in `module/src/`, headers in
`module/include/`, and the Kbuild fragment in `module/Kbuild`.

The top-level scripts and Makefile are development tooling. The optional
PowerShell scripts under `host/` are helpers for VMware Workstation on Windows.
