# Linux Kernel Module Debug Lab

A template for building and **source-debugging** out-of-tree Linux kernel
modules against one or more target VMs. Drop your module under `module/`,
point the lab at a target, press F5 — step through your code (and into
kernel code) in VS Code or `gdb -tui`.

What you get out of the box:

- **One slot, any module.** `module/` is your project; the lab is generic.
- **Per-target builds.** Cross-build the same source against multiple
  target kernels without polluting your tree.
- **Breakpoints just work.** DWARF `-ffile-prefix-map` is injected for
  you so IDE breakpoints by absolute path bind to your real source files.
- **Step into the kernel.** With one flag (`--debug-symbols`), the lab
  pulls down `vmlinux` + kernel source and wires GDB `substitute-path`
  so you can step from your module's read handler into `vfs_read`.
- **Two debug methods.** In-kernel KGDB over serial (`kgdb`) and any
  hypervisor GDB stub (`qemu`, also VMware's `debugStub`).
- **One-command flow.** Four numbered scripts + a VS Code F5.

The repo ships with a small worked example (`examples/chuck_norise/`) so
you can run the whole flow end-to-end before writing a line of module
code.

---

## Quickstart

You need a **Debian-based dev host** (Debian, Ubuntu, WSL Ubuntu, …) and
at least one **Ubuntu target VM** reachable over SSH. Five steps from a
fresh clone to a stopped breakpoint:

```bash
# 0. clone + configure
git clone <this-repo> kmod-debug-lab && cd kmod-debug-lab
cp lab.example.env lab.local.env
$EDITOR lab.local.env            # set TARGET_SSH_*, endpoints, etc.

# 1. one-time target setup (installs headers, vmlinux dbg, kernel source)
./scripts/01-provision-target.sh server qemu --debug-symbols
# ...reboot the target VM so new GRUB args take effect...

# 2. one-time host setup (syncs everything to .kernel-cache/server/)
./scripts/02-setup-host-build.sh server

# 3. try the example module (replace with your own when ready)
cp -r examples/chuck_norise/. module/
./scripts/03-build-module.sh server

# 4. deploy + load on the target
./scripts/04-deploy-debug-vscode.sh server qemu

# 5. open the repo in VS Code and press F5 ("Kernel: cppdbg")
code .
```

Set a breakpoint in `module/src/hello.c` and one in `vfs_read` — both
bind. You're stepping through kernel code from your module.

---

## How the pieces fit

```
module/                        your module project (Makefile + sources)
examples/chuck_norise/         worked example you can copy into module/

scripts/01-provision-target.sh target-side: install headers, vmlinux dbg, source, GRUB args
scripts/02-setup-host-build.sh dev-host: sync headers + vmlinux + kernel source into .kernel-cache/
scripts/03-build-module.sh     dev-host: build module/ via Kbuild against the synced headers
scripts/04-deploy-debug-vscode.sh   dev-host: upload, insmod, write .gdb/<target>-<method>.gdb

.kernel-cache/<target>/        per-target build/source/vmlinux cache (gitignored)
build/                         per-target intermediate + final .ko (gitignored)
.gdb/                          generated GDB init files (gitignored, regenerated on F5)

host/                          optional helpers for VMware-on-Windows users
lab.example.env -> lab.local.env  per-machine config (gitignored copy)
```

The numbered scripts are designed to be run in order. After the one-time
01 + 02 against a target, the inner loop is **03 → 04 → F5** (or just F5,
which runs 04 as a prelaunch task and rebuilds via 03 if you ran it
manually first).

---

## The `module/` contract

`module/` is the lab's only slot for your kernel module project. The lab
does not know your module's name, source layout, or behavior; it expects
exactly:

- **A standard Kbuild file** at `module/Makefile` (or `module/Kbuild`):

  ```makefile
  obj-m += my_module.o
  my_module-y := src/main.o src/util.o
  ccflags-y := -I$(src)/include -g -DDEBUG
  ```

  See `examples/chuck_norise/Makefile` for the canonical shape, including
  the optional `ifndef KERNELRELEASE` wrapper that lets you also run plain
  `make` directly in `module/`.

- **Exactly one `obj-m` entry per build.** The lab discovers the module
  name from the produced `<name>.ko` — you don't declare it anywhere
  else.

- **Optional:** a `debug_delay_ms` module parameter:

  ```c
  static unsigned int debug_delay_ms = 5000;
  module_param(debug_delay_ms, uint, 0644);
  ```

  When present, scripts/04 passes the value from `DEBUG_LOAD_DELAY_MS`
  (in `lab.local.env`, default 5000 ms) so your `module_init` sleeps
  long enough for the host to read `/sys/module/<name>/sections/*` and
  for you to break in GDB before init does anything. Modules without
  the parameter would reject `insmod foo.ko debug_delay_ms=...` with
  `-EINVAL`; the loader catches that and retries with a plain `insmod`,
  so undeclared modules still load.

Source layout, headers, license — those are yours. The lab passes
through whatever your Kbuild file declares.

---

## Configuring the lab

Copy the example env and edit it for your machines:

```bash
cp lab.example.env lab.local.env
```

Targets are **data, not variable prefixes**. Add a profile name to
`TARGETS`, then add entries to the `TARGET_*` maps under that name:

```bash
TARGETS=(desktop server)

declare -A TARGET_SSH_HOST=(
  [desktop]=ubuntu-desktop.local
  [server]=ubuntu-server.local
)
declare -A TARGET_SSH_USER=([desktop]=user [server]=user)
declare -A TARGET_SSH_PASS=([desktop]= [server]=)  # empty when using SSH keys

declare -A TARGET_DEBUG_ENDPOINT_QEMU=(
  [desktop]=127.0.0.1:1234
  [server]=127.0.0.1:1234
)
```

Endpoints are split per debug method
(`TARGET_DEBUG_ENDPOINT_KGDB` and `TARGET_DEBUG_ENDPOINT_QEMU`). Either
map may be left empty per target if you don't use that method. Script 04
errors clearly if you pick a method without an endpoint.

Target names accept `[A-Za-z][A-Za-z0-9_-]*`. The VS Code task picker
accepts any name you type — no editing of `.vscode/` needed when adding
a target.

---

## Debug methods

Provisioning (script 01) and deploy (script 04) both take a
`<kgdb|qemu>` argument:

- **`kgdb`** — in-kernel KGDB over the guest's serial port. Script 01
  adds `kgdboc=ttyS0,115200` and `sysrq_always_enabled=1` to the guest's
  GRUB command line. Break with `echo g | sudo tee /proc/sysrq-trigger`
  on the target. Useful when you cannot change the hypervisor's command
  line (VMware Workstation is the common case).

- **`qemu`** — the hypervisor's built-in GDB stub
  (QEMU's `-gdb tcp::PORT` / `-s`, VMware's `debugStub.listen.guest64`).
  No KGDB in the guest; the hypervisor halts the vCPU directly.

Neither method assumes any in-module `kgdb_breakpoint()` call. In both,
you break manually after script 04 finishes.

### QEMU gdbstub

```text
qemu-system-x86_64 ... -gdb tcp::1234
```

Use `-S` to pause the vCPU at boot. Without `-S`, the guest runs until
GDB connects.

### VMware debug stub

Power off the VM, edit the VM's `.vmx`:

```text
debugStub.listen.guest64 = "TRUE"
debugStub.port.guest64 = "8864"
debugStub.listen.guest64.remote = "TRUE"
debugStub.hideBreakpoints = "FALSE"
```

Same shape as the QEMU stub — set
`TARGET_DEBUG_ENDPOINT_QEMU[server]=127.0.0.1:8864`.

### KGDB over serial → TCP

Set up a serial bridge from the guest's `/dev/ttyS0` to a TCP listener
GDB can connect to. How depends on the hypervisor:

- **QEMU:** `-serial tcp:127.0.0.1:5520,server,nowait`
- **VMware Workstation on Windows:** named pipe in the VM's serial port
  + `host/bridge-kgdb.ps1`:

  ```powershell
  .\host\bridge-kgdb.ps1 -PipeName kgdb-server -Port 5520
  ```

Provision the target with `kgdb`:

```bash
./scripts/01-provision-target.sh server kgdb
```

`TARGET_KGDB_TTY` and `TARGET_KGDB_BAUD` in `lab.local.env` must match
the GRUB args added by provisioning (defaults `ttyS0` / `115200`).

Useful sanity check before F5:

```bash
nc -vz 127.0.0.1 5520
```

---

## Stepping into kernel code

Pass `--debug-symbols` to script 01 to install both the matching
`vmlinux` debug image and the `linux-source-X` package on the target.
Script 02 syncs both, extracts the source on the host, and creates a
stable `.kernel-cache/<target>/source` symlink.

Script 04 then asks `addr2line` where `start_kernel` lives in `vmlinux`
(always `<build-prefix>/init/main.c`) and emits the corresponding GDB
remap into the generated `.gdb` file:

```text
set substitute-path <build-prefix> <local-source-root>
directory <local-source-root>
```

That's it — set a breakpoint in `vfs_read` and step through it.

This step gracefully degrades. If `vmlinux` is missing, script 04 errors
clearly. If the kernel source wasn't synced, script 04 prints a one-line
note and continues — module debugging still works; you just see
disassembly when stepping into kernel functions. Check
`.gdb/<target>-<method>-loader.log` for details when something is off.

---

## Build outputs

```
build/intermediate/<target>/<kernel>/    staged Kbuild tree (recursive symlinks back to module/)
build/artifacts/<target>/<kernel>/<name>.ko   final module
.kernel-cache/<target>/build              -> synced linux-headers
.kernel-cache/<target>/source             -> synced linux-source (when --debug-symbols)
.kernel-cache/<target>/vmlinux            debug-symbol vmlinux from the target
.kernel-cache/current -> <last-target>    drives bare `make` and IntelliSense
.gdb/<target>-<method>.gdb                full GDB init: arch, vmlinux, target remote, sourced symbols
.gdb/<target>-<method>-attached.gdb       trimmed variant for IDEs that already attach themselves
.gdb/<target>-<method>-loader.log         output of remote insmod + section discovery
.gdb/current-debug{.gdb,-attached.gdb}    symlinks the VS Code launch configs read (re-pointed each F5)
```

`build/`, `.kernel-cache/`, `.gdb/`, `lab.local.env`, and
`compile_commands.json` are gitignored.

---

## Troubleshooting

**`sshpass: command not found`.** You configured `TARGET_SSH_PASS`. On
the dev host: `sudo apt-get install -y sshpass`. Leave
`TARGET_SUDO_PASS` empty when the sudo password matches the SSH
password.

**F5 fails with `target remote ... Connection timed out`.** The endpoint
in `.gdb/current-debug.gdb` isn't reachable from the dev host. Verify
with `nc -vz <host> <port>`. On WSL, the Windows host address is often
in `/etc/resolv.conf`:

```bash
grep nameserver /etc/resolv.conf
```

After editing `lab.local.env`, re-run F5 so script 04 regenerates the
`.gdb/` files.

**GDB connects but the module never loads.** Check
`.gdb/<target>-<method>-loader.log` for the insmod error. You can also
SSH in and try the insmod by hand:

```bash
ssh <target> sudo insmod /tmp/kmod-debug-lab/<name>.ko
ssh <target> sudo dmesg | tail -40
```

**Breakpoints bind to files under `build/intermediate/...`.** Re-run F5
so `.gdb/current-debug.gdb` is regenerated with the correct
`substitute-path`. Don't edit `.gdb/` by hand — it's regenerated every
F5.

**VS Code shows include squiggles for `linux/module.h`.** Script 02
hasn't synced the headers yet, or you switched targets and IntelliSense
is caching old paths. Re-run `scripts/02-setup-host-build.sh <target>`
and `C/C++: Reset IntelliSense Database` from the command palette.

**`/sys/module/<name>/sections/.text` didn't appear within 30s.** Your
module either failed to load, or it's slow to init on the target. The
loader log will show `insmod` output. Bump the timeout with
`INSMOD_WAIT_SECS=60 ./scripts/04-... ...` if needed.

---

## Adding a new target OS

Currently only `TARGET_OS[*]=ubuntu` is implemented in scripts 01 and 02.
Adding (say) Fedora means teaching script 01 how to install headers /
dbgsym / source via `dnf`, and teaching script 02 how to discover the
header tree paths under `/usr/src/`. Both scripts check `target_os` near
the top and fail fast on unknown values — that's where to add a backend.
PRs welcome.

---

## License

MIT — see [LICENSE](LICENSE). Your module under `module/` is yours; the
lab's license does not impose terms on what you build.
