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

For debugging, GDB on the development host connects to an IP address and port.
That endpoint can be opened however you like. This repo documents two provider
options: VMware's built-in debug stub and a VMware serial port bridged to TCP.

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

The debug endpoint is the host and port that GDB should connect to from the
development host:

```bash
declare -A TARGET_DEBUG_ENDPOINT=(
  [server]=127.0.0.1:8864
)
```

For now, target provisioning and header sync implement `TARGET_OS[...]=ubuntu`.
Adding another target distro should happen by adding a new target OS backend to
the scripts instead of special-casing a profile name.

## Prepare A Target

Provisioning is target-side setup. It currently supports Ubuntu targets.

```bash
./scripts/01-provision-target.sh server
```

This installs the running target kernel's headers and `rsync`. It also prepares
the target for the serial KGDB path by adding boot arguments such as:

```text
kgdboc=ttyS0,115200 nokaslr sysrq_always_enabled=1
```

Reboot the target VM after provisioning.

For source debugging with full kernel symbols, provision with debug symbols:

```bash
./scripts/01-provision-target.sh server --debug-symbols
```

Then sync the target kernel headers, build tree, and optional `vmlinux` into the
development host:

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

The VS Code debug configuration uses the same target-picking mechanism as the
build tasks. The checked-in picker includes `desktop` and `server`; add new
profile names to `.vscode/tasks.json` if you add more target profiles.

1. Select `Kernel: Debug`.
2. Press F5.
3. VS Code runs the `Kernel: Deploy Debug` prelaunch task.
4. The task prompts for `kernelTarget`.
5. `scripts/04-deploy-debug-vscode.sh <target>` uploads and loads `hello.ko`,
   prepares module symbols, and writes the current GDB files under `.gdb/`.
6. VS Code starts GDB and sources `.gdb/current-kgdb.gdb`.

Source debugging through `scripts/04-deploy-debug-vscode.sh` and the VS Code
launch task is still work in progress. The current goal is to load module
symbols and stop in `module/src/hello.c`.

The generated GDB script sets the kernel architecture to `i386:x86-64`, loads
the target `vmlinux`, adds module symbols from `/sys/module/hello/sections/*`,
and maps staged Kbuild paths back to the real files under `module/`.

## Debug Endpoint Options

GDB only needs an endpoint in this form:

```text
<ip-address>:<port>
```

Put that value in `TARGET_DEBUG_ENDPOINT` in `lab.local.env`. The endpoint can
come from VMware's debug stub, the serial bridge below, or any other bridge that
speaks GDB remote protocol.

### Option A: VMware Debug Stub (Recommended)

Power off the VM, open the target VM's `.vmx` file, and add:

```text
debugStub.listen.guest64 = "TRUE"
debugStub.port.guest64 = "8864"
debugStub.listen.guest64.remote = "TRUE"
debugStub.hideBreakpoints = "FALSE"
```

Start the VM after saving the `.vmx` file. Then set the matching endpoint:

```bash
declare -A TARGET_DEBUG_ENDPOINT=(
  [server]=127.0.0.1:8864
)
```

If the development host cannot reach the VMware host's loopback address, use an
address for the VMware host that is reachable from the development host. If both
VMs may run at the same time, give each VM a different
`debugStub.port.guest64` value.

This option does not need a VMware serial port or the PowerShell bridge.

### Option B: VMware Serial Port To TCP

Use this path if you want Linux KGDB over a virtual serial port:

```text
VS Code -> GDB -> TCP port -> named pipe -> VMware serial port -> Ubuntu KGDB
```

In VMware Workstation, power off the VM and add a serial port:

1. Select `Use named pipe`.
2. Set a unique pipe name.
3. Select `This end is the server`.
4. Select `The other end is an application`.
5. Enable `Connect at power on`.

The repo defaults are:

```text
desktop VM: \\.\pipe\kgdb-desktop
server VM:  \\.\pipe\kgdb-server
```

Start the bridge from Windows PowerShell on the VMware host:

```powershell
powershell -ExecutionPolicy Bypass -File .\host\bridge-kgdb.ps1 -Target server
```

The default server bridge is:

```text
\\.\pipe\kgdb-server  <->  127.0.0.1:5520
```

Set the matching endpoint:

```bash
declare -A TARGET_DEBUG_ENDPOINT=(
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
nc -vz 127.0.0.1 8864
```

For the serial bridge, you can also check from Windows PowerShell:

```powershell
Test-NetConnection 127.0.0.1 -Port 5520
```

If the VMware host can connect but the development host cannot, use an address
for the VMware host that the development host can reach instead of `127.0.0.1`.
On WSL, the Windows host address is often listed as the resolver:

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
`.gdb/current-kgdb.gdb` is not reachable from the development host. Check
`TARGET_DEBUG_ENDPOINT[target]` and verify that your endpoint provider is
listening.

If GDB connects but the module does not load, inspect:

```bash
cat .gdb/server-loader.log
```

Use the target-specific log name for the selected target, for example
`.gdb/desktop-loader.log`.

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
