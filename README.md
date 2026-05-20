# Ubuntu 24.04 Kernel Module Debug Lab

This repo is a WSL-first lab for building a Linux kernel module and
experimenting with source debugging on VMware Ubuntu 24.04 LTS Desktop and
Server targets.

The sample module builds as `hello.ko` and exposes `/dev/chuck_norise`. Reads
repeat the exact string `chuck norise!`, preserving the file offset for each
open file descriptor.

## Quick Start

1. Copy `lab.example.env` to `lab.local.env`.
2. Fill in the SSH values for `desktop` and `server`. Fill in the debug
   endpoint values too if you want to use F5 debugging.
3. Provision each VM once, then reboot it:

```bash
./scripts/01-provision-target.sh desktop
./scripts/01-provision-target.sh server
```

4. Sync each target's kernel headers into WSL:

```bash
./scripts/02-setup-wsl-build.sh desktop
./scripts/02-setup-wsl-build.sh server
```

5. Build from VS Code Remote-WSL with `Ctrl+Shift+B`.
6. To try source debugging, configure one of the debug endpoint options below,
   then choose `Kernel: Debug desktop` or `Kernel: Debug server` and press F5.

## Building

In VS Code Remote-WSL, `Ctrl+Shift+B` runs the default `Kernel: Build` task.
The task prompts for `kernelTarget` and runs:

```bash
./scripts/03-build-module.sh <desktop|server>
```

The built module is written to:

```text
build/artifacts/<target>/<kernel>/hello.ko
```

Build intermediates are kept under `build/intermediate/<target>/<kernel>/`, so
Kbuild does not leave `.o`, `.cmd`, `Module.symvers`, or `modules.order` files
in the repo root or `module/src/`.

Running plain `make` uses `.kernel-cache/current` when it exists. The setup
script updates that link to the most recently synced target.

## Source Debugging Status

Source debugging is work in progress. The pieces under active development are
`scripts/04-deploy-debug-vscode.sh` and the VS Code launch tasks.

Today, F5 runs the matching deploy/debug task for the selected target. Script 04
expects `hello.ko` to already exist, uploads it to the VM, loads it, reads the
module section addresses from `/sys/module/hello/sections/*`, writes a GDB
symbol file under `.gdb/`, and generates the GDB startup script that VS Code
uses. The current goal is to load module symbols and stop in
`module/src/hello.c`; expect rough edges while this flow is being tightened.

The VS Code launch configs pin the debugger architecture to `x64` while the
generated GDB script sets GDB's kernel architecture to `i386:x86-64`. This
avoids debug-adapter architecture auto-detection failures and lets GDB use the
Linux kernel architecture name it expects. The deploy script also maps generated
Kbuild source paths back to `module/` with `set substitute-path`, so source
stepping opens the real module files instead of the staged build symlinks.

If F5 fails at `target remote <host>:<port>` with a timeout, GDB could not reach
the endpoint configured by `<TARGET>_KGDB_ENDPOINT` in `lab.local.env`. Check
that the VMware debug stub or serial bridge is listening on the same host/port
and is reachable from WSL before starting the VS Code debug launch.

## Debug Endpoint Options

GDB runs in WSL and needs a TCP endpoint for the target VM. Use one of these
options, then put that host and port in `<TARGET>_KGDB_ENDPOINT` in
`lab.local.env`. The variable name says `KGDB`, but it is also used for the
VMware debug stub endpoint.

### Option A: VMware Debug Stub (Recommended)

Power off the VM, open the target VM's `.vmx` file, and add:

```text
debugStub.listen.guest64 = "TRUE"
debugStub.port.guest64 = "8864"
debugStub.listen.guest64.remote = "TRUE"
debugStub.hideBreakpoints = "FALSE"
```

Start the VM after saving the `.vmx` file. Set the matching endpoint in
`lab.local.env`, for example:

```env
SERVER_KGDB_ENDPOINT=127.0.0.1:8864
```

If WSL cannot reach the Windows loopback address, use the Windows host address
visible from WSL instead. If both VMs may run at the same time, give each VM a
different `debugStub.port.guest64` value and match that port in
`lab.local.env`.

This option does not need a VMware serial port or the PowerShell bridge.

### Option B: VMware Serial Port And Bridge

Use this if you prefer Linux KGDB over a virtual serial port, or if the VMware
debug stub is not available in your VMware setup. The data path is:

```text
VS Code in WSL -> GDB -> TCP port on Windows -> named pipe -> VMware serial port -> Ubuntu KGDB
```

The VM exposes a virtual serial port as a Windows named pipe. GDB cannot connect
to that pipe directly from WSL, so `host/bridge-kgdb.ps1` listens on a TCP port
and forwards bytes between TCP and the VMware named pipe.

#### Configure The VMware Serial Port

Power off the VM before changing virtual hardware. In VMware Workstation:

1. Open the VM settings.
2. Add a `Serial Port` if the VM does not already have one.
3. Select `Use named pipe`.
4. Set the pipe name.
5. Select `This end is the server`.
6. Select `The other end is an application`.
7. Enable `Connect at power on`.

Use one pipe per VM. The repo defaults are:

```text
desktop VM: \\.\pipe\kgdb-desktop
server VM:  \\.\pipe\kgdb-server
```

The first serial port in the VM normally appears as `ttyS0` inside Ubuntu. If
you add more serial ports or change the VM hardware order, adjust
`<TARGET>_KGDB_TTY` in `lab.local.env`.

#### Configure The Lab Environment

`lab.local.env` connects the VM serial device to the TCP endpoint used by GDB.
The default server values are:

```env
SERVER_KGDB_ENDPOINT=127.0.0.1:5520
SERVER_KGDB_TTY=ttyS0
SERVER_KGDB_BAUD=115200
```

The default desktop values are:

```env
DESKTOP_KGDB_ENDPOINT=127.0.0.1:5510
DESKTOP_KGDB_TTY=ttyS0
DESKTOP_KGDB_BAUD=115200
```

The endpoint port must match the TCP port passed to `host/bridge-kgdb.ps1`.
The TTY and baud rate must match the guest kernel boot argument configured by
the provisioning script.

#### Provision The Guest For KGDB

From WSL, run provisioning for the target and reboot the VM:

```bash
./scripts/01-provision-target.sh server
```

Provisioning installs the target kernel headers and updates GRUB with KGDB boot
arguments like:

```text
kgdboc=ttyS0,115200 nokaslr sysrq_always_enabled=1
```

Reboot is required. Without the reboot, the target kernel is still running
without KGDB on the serial port.

For source debugging against full kernel symbols, provision with debug symbols:

```bash
./scripts/01-provision-target.sh server --debug-symbols
```

Then sync the target kernel headers and `vmlinux` into WSL:

```bash
./scripts/02-setup-wsl-build.sh server
```

#### Start The Windows Pipe-To-TCP Bridge

Run the bridge from Windows PowerShell, not from WSL. Start it before pressing
F5 in VS Code.

For the server target:

```powershell
powershell -ExecutionPolicy Bypass -File .\host\bridge-kgdb.ps1 -Target server
```

This forwards:

```text
\\.\pipe\kgdb-server  <->  127.0.0.1:5520
```

For the desktop target:

```powershell
powershell -ExecutionPolicy Bypass -File .\host\bridge-kgdb.ps1 -Target desktop
```

This forwards:

```text
\\.\pipe\kgdb-desktop  <->  127.0.0.1:5510
```

If your VMware pipe or TCP port is different, override the defaults:

```powershell
powershell -ExecutionPolicy Bypass -File .\host\bridge-kgdb.ps1 `
  -Target server `
  -PipeName "\\.\pipe\my-kgdb-pipe" `
  -Port 5520
```

Leave the PowerShell window open while debugging. It should print that it is
waiting for a GDB TCP connection. When VS Code starts debugging, it should print
that GDB connected and that the named pipe connected.

## Verify The Debug Endpoint

From Windows PowerShell:

```powershell
Test-NetConnection 127.0.0.1 -Port 5520
```

From WSL, if `nc` is installed:

```bash
nc -vz 127.0.0.1 5520
```

If Windows can connect but WSL cannot, use the Windows host address visible from
WSL instead of `127.0.0.1`:

```bash
grep nameserver /etc/resolv.conf
```

Then update `lab.local.env`:

```env
SERVER_KGDB_ENDPOINT=<windows-host-ip>:5520
```

Run F5 again after changing `lab.local.env` so
`scripts/04-deploy-debug-vscode.sh` regenerates `.gdb/server-kgdb.gdb` with the
new endpoint.

## Start VS Code Debugging

In VS Code Remote-WSL:

1. Press `Ctrl+Shift+B` and choose the target when prompted. This runs
   `Kernel: Build`.
2. Choose `Kernel: Debug server` or `Kernel: Debug desktop`.
3. Put a breakpoint in `module/src/hello.c` or let the module stop at
   `kgdb_breakpoint()`.
4. Press F5.

The build task runs:

```bash
./scripts/03-build-module.sh server
```

The matching debug prelaunch task then runs:

```bash
./scripts/04-deploy-debug-vscode.sh server
```

Script 04 uploads `hello.ko`, removes any old `hello` module, inserts the new
module with a short `debug_delay_ms`, discovers the module section addresses
from `/sys/module/hello/sections/*`, writes `.gdb/server-module-symbols.gdb`,
and generates `.gdb/server-kgdb.gdb`. VS Code then starts GDB and sources that
generated script.

The expected order is:

1. VM is running with either the VMware debug stub enabled or the serial bridge
   connected.
2. TCP endpoint is reachable from WSL.
3. `Ctrl+Shift+B` builds `hello.ko`.
4. F5 runs the matching deploy prelaunch task.
5. Script 04 loads `hello.ko` and prepares the generated GDB files.
6. VS Code starts GDB and sources the generated script.
7. GDB connects to the configured endpoint while the module is still inside
   `debug_delay_ms`.
8. The target should stop at `kgdb_breakpoint()` in `module/src/hello.c`.

## Troubleshooting

If F5 fails with `target remote ... Connection timed out`, the endpoint in
`.gdb/server-kgdb.gdb` is not reachable from WSL. Check that
`SERVER_KGDB_ENDPOINT` or `DESKTOP_KGDB_ENDPOINT` uses the reachable host and
port. For the recommended VMware debug stub path, confirm the `.vmx` debugStub
settings and port. For the serial bridge path, confirm `host/bridge-kgdb.ps1`
is still running.

If the bridge says the TCP client connected but named-pipe connection fails,
check the VMware serial-port pipe name and make sure the VM is powered on with
the serial port connected at power on.

If GDB connects but the module does not load, inspect:

```bash
cat .gdb/server-loader.log
```

If breakpoints bind to files under `build/intermediate/...`, the generated GDB
script should map them back to `module/` using `set substitute-path`. Regenerate
the script by pressing F5 again after any script changes.

The module source is self-contained under `module/`: C files in `module/src/`,
headers in `module/include/`, and the module Kbuild fragment in
`module/Kbuild`. The top-level scripts and Makefile are lab/build tooling.

For full kernel symbols, run provisioning with `--debug-symbols`:

```bash
./scripts/01-provision-target.sh desktop --debug-symbols
```

Without that flag, provisioning only installs target headers, `rsync`, and KGDB
boot arguments. Module builds still work.

If you use SSH passwords instead of keys, set `DESKTOP_SSH_PASS` or
`SERVER_SSH_PASS` in `lab.local.env` and install `sshpass` in WSL:

```bash
sudo apt-get install -y sshpass
```

Leave `<TARGET>_SUDO_PASS` empty when the sudo password is the same as the SSH
password.

## VS Code Include Errors

The C/C++ extension reads `.vscode/c_cpp_properties.json`. It expects target
kernel headers under `.kernel-cache/<target>/build`, which are created by:

```bash
./scripts/02-setup-wsl-build.sh desktop
./scripts/02-setup-wsl-build.sh server
```

Before that sync runs, VS Code can still show include squiggles for kernel
headers such as `linux/module.h` or `linux/fs.h`. If the squiggles remain after
syncing headers, run `C/C++: Reset IntelliSense Database` from the command
palette and select the matching configuration: `Linux kernel module - desktop`
or `Linux kernel module - server`.

The IntelliSense configuration deliberately mirrors Kbuild's compile context:
GNU C mode, `__KERNEL__`, `MODULE`, `CC_USING_FENTRY`, Ubuntu's kernel include
directory, and the forced kernel headers `compiler-version.h`, `kconfig.h`, and
`compiler_types.h`. Without those forced headers, VS Code parses kernel headers
as ordinary C and reports false errors for `CONFIG_*`, `IS_ENABLED()`, ftrace,
and other kernel-only macros even when `make` builds successfully.

## Reading The Device

For a quick smoke test after loading the module:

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

## Snapshot Restore

VMware snapshot restore is host-only. Run `host/restore-snapshot.ps1` manually
from Windows PowerShell, not from WSL or VS Code Remote-WSL.
