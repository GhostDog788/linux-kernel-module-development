#!/usr/bin/env bash
# Deploy the built module to a target, load it, and write the GDB init files
# VS Code (or `gdb -tui`) needs to attach and source-debug it.
#
# Steps:
#   1. Free the debug-endpoint TCP port from any stale GDB clients. Both
#      KGDB's serial bridge and QEMU's gdbstub serve one client at a time,
#      so any leftover gdb owning that socket blocks fresh attaches. This
#      script kills any *local* gdb process holding the endpoint — be aware
#      if you have unrelated gdb sessions on the same host:port.
#   2. Upload module/<name>.ko to the target.
#   3. Insmod it (with debug_delay_ms if the module declares the param,
#      falling back to a plain insmod otherwise).
#   4. Poll /sys/module/<name>/sections/ for the module's runtime load
#      addresses; convert to an `add-symbol-file ... -s .name addr ...`
#      line saved as the per-(target,method) symbols file.
#   5. Emit .gdb/<target>-<method>.gdb and -attached.gdb variants, plus
#      current-debug{,attached}.gdb and current-vmlinux symlinks the IDE
#      launch configs point at.
#
# Env knobs (default values in parens):
#   DEBUG_LOAD_DELAY_MS (5000)  passed to the module if it declares debug_delay_ms
#   INSMOD_WAIT_SECS    (30)    how long to wait for /sys/module/.../sections/.text
set -euo pipefail

usage() {
	echo "usage: $0 <target> <kgdb|qemu>" >&2
	exit 2
}

target="${1:-}"
debug_method="${2:-}"
case "$debug_method" in kgdb|qemu) ;; *) usage ;; esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$repo_root/scripts/lib/common.sh"
validate_target "$target" "usage: $0 <target> <kgdb|qemu>"

env_file="$(lab_env_file "$repo_root")"
# shellcheck source=/dev/null
source "$env_file"
lab_load_target "$target"

endpoint_key="DEBUG_ENDPOINT_${debug_method^^}"
debug_endpoint="$(target_require_cfg "$target" "$endpoint_key")"
debug_delay_ms="${DEBUG_LOAD_DELAY_MS:-5000}"
insmod_wait_secs="${INSMOD_WAIT_SECS:-30}"

# --- Locate built artifact + vmlinux --------------------------------------

cache_dir="$repo_root/.kernel-cache/$target"
kernel_file="$cache_dir/kernel.release"
vmlinux="$cache_dir/vmlinux"

[[ -f "$kernel_file" ]] ||
	die "missing kernel cache for $target; run: scripts/02-setup-host-build.sh $target"

[[ -f "$vmlinux" ]] ||
	die "missing $vmlinux — source debugging needs the matching vmlinux from the target.
- install + sync it with:
    scripts/01-provision-target.sh $target $debug_method --debug-symbols
    scripts/02-setup-host-build.sh $target"

kernel="$(<"$kernel_file")"

# Preflight: connection + sudo work, and the target is still running the
# kernel we cached. If the target rebooted into a different kernel since
# scripts/02 ran, vmlinux symbols won't match runtime addresses and GDB
# would silently show wrong source lines.
lab_check_connection
live_kernel="$(lab_ssh 'uname -r')"
if [[ "$live_kernel" != "$kernel" ]]; then
	die "kernel mismatch: target is now running '$live_kernel' but cache has '$kernel'.
- if the target was rebooted into a new kernel, re-sync:
    scripts/01-provision-target.sh $target $debug_method --debug-symbols   # if you also need the new vmlinux
    scripts/02-setup-host-build.sh $target
- if you booted the wrong kernel, reboot back into $kernel"
fi

artifact_dir="$repo_root/build/artifacts/$target/$kernel"
intermediate_dir="$repo_root/build/intermediate/$target/$kernel"
module_dir="$repo_root/module"

mapfile -t artifacts < <(find "$artifact_dir" -maxdepth 1 -name '*.ko' -type f | sort)
case ${#artifacts[@]} in
	0) die "no .ko under $artifact_dir; run: scripts/03-build-module.sh $target" ;;
	1) ;;
	*)
		echo "expected one .ko under $artifact_dir; found:" >&2
		printf '  %s\n' "${artifacts[@]}" >&2
		die "the lab assumes a single obj-m per build. Merge sources into one module (obj-m += foo.o; foo-y := a.o b.o ...) or split into separate module/ trees."
		;;
esac
artifact="${artifacts[0]}"
module_name="$(basename "$artifact" .ko)"

# --- GDB output paths -----------------------------------------------------

gdb_dir="$repo_root/.gdb"
mkdir -p "$gdb_dir"

symbols_file="$gdb_dir/$target-$debug_method-module-symbols.gdb"
gdb_file="$gdb_dir/$target-$debug_method.gdb"
gdb_attached_file="$gdb_dir/$target-$debug_method-attached.gdb"
loader_log="$gdb_dir/$target-$debug_method-loader.log"

rm -f "$symbols_file" "$loader_log"

# --- Free the debug endpoint from stale GDB clients -----------------------
#
# Both KGDB's serial bridge and QEMU's gdbstub serve one client at a time.
# A zombie gdb left over from a previous session sits in the endpoint's
# accept queue and blocks fresh attaches. We best-effort kill any local gdb
# process that holds a connection to the endpoint. Errors here never fail
# the deploy — at worst the user has to `killall gdb` manually.
#
# `lsof -ti` is more robust than parsing `ss -ntp` output: it gives one PID
# per line and won't break across iproute2 versions.
free_debug_endpoint() {
	command -v lsof >/dev/null 2>&1 || return 0
	local host="${debug_endpoint%:*}" port="${debug_endpoint##*:}"
	local pids
	pids="$(lsof -ti "@$host:$port" 2>/dev/null || true)"
	local gdb_pids=()
	local pid
	for pid in $pids; do
		[[ "$(ps -p "$pid" -o comm= 2>/dev/null || true)" == "gdb" ]] && gdb_pids+=("$pid")
	done
	if [[ ${#gdb_pids[@]} -gt 0 ]]; then
		echo "killing leftover gdb clients on $debug_endpoint:"
		ps -p "${gdb_pids[@]}" -o pid,cmd 2>/dev/null | tail -n +2 | sed 's/^/  /' || true
		kill -9 "${gdb_pids[@]}" 2>/dev/null || true
		sleep 0.3
	fi
}
free_debug_endpoint || true

# --- Upload + load on target ----------------------------------------------

remote_module="$LAB_REMOTE_DIR/$module_name.ko"

echo "uploading $artifact -> $LAB_SSH_TARGET:$remote_module"
lab_ssh "mkdir -p '$LAB_REMOTE_DIR'"
lab_scp_to "$artifact" "$remote_module"
# Verify the upload — a truncated .ko would silently insmod-fail with cryptic
# "invalid module format" errors.
local_size="$(stat -c %s "$artifact")"
remote_size="$(lab_ssh "stat -c %s '$remote_module' 2>/dev/null" | tr -d '[:space:]')"
[[ "$remote_size" == "$local_size" ]] ||
	die "upload size mismatch: local $local_size bytes, remote ${remote_size:-missing} bytes; retry scripts/04 or check disk space on the target"

# Load the module and discover the addresses /sys/module/<name>/sections/
# exposes once it's live. The insmod runs inside a single nohup'd sh -c so
# the debug_delay_ms-then-plain-insmod fallback chains correctly: if we
# instead ran two `nohup ... &` invocations the shell would background them
# independently and the `||` between them would be a no-op (it'd just check
# the success of the backgrounding, not the insmod itself).
#
# Output is captured to $loader_log; we surface either the success tail
# line or the full log on failure.
load_and_discover_symbols() {
	echo "loading $module_name on $target (debug_delay_ms=$debug_delay_ms)"
	lab_ssh_sudo "rmmod '$module_name' >/dev/null 2>&1 || true"
	# Background insmod on the target so we can poll /sys/module/.../sections
	# in parallel with the module's debug_delay_ms sleep.
	#
	# Three subtleties:
	#   - `<&0` keeps sudo's stdin attached to the SSH-inherited pipe (where
	#     the password arrives). Non-job-control bash automatically redirects
	#     backgrounded processes' stdin to /dev/null UNLESS the command has
	#     its own stdin redirection — without `<&0`, sudo would see EOF
	#     instead of the password and silently fail to authenticate.
	#   - `& sleep 1` keeps the SSH session open long enough for sudo to
	#     read the password and exec into nohup. The sleep is short because
	#     sudo authentication is fast; if SSH closed earlier the in-flight
	#     password write could be lost.
	#   - The orphaned nohup+sh+insmod chain survives session exit because
	#     non-interactive bash doesn't huponexit.
	#
	# The `|| insmod ...` falls back when the module doesn't declare a
	# debug_delay_ms parameter (the kv arg would otherwise reject with EINVAL).
	lab_ssh_sudo "nohup sh -c 'insmod \"$remote_module\" debug_delay_ms=\"$debug_delay_ms\" 2>/dev/null || insmod \"$remote_module\"' > '$LAB_REMOTE_DIR/insmod.log' 2>&1 <&0 & sleep 1"

	echo "polling /sys/module/$module_name/sections/ (timeout ${insmod_wait_secs}s)"

	# Dump every readable file under /sys/module/<name>/sections/. Discovery
	# is dynamic so modules with non-standard sections (.text.hot, custom
	# __ksymtab subsections, ...) get their addresses picked up too.
	#
	# The sh -c body MUST be single-quoted in the SSH command so the outer
	# remote bash doesn't expand $(ls -A) and $f before sh -c sees them.
	# With double quotes, the outer bash would evaluate the substitution in
	# its own CWD; the for loop would iterate over the wrong filenames and
	# we'd never find .text — even though the module had already loaded.
	local dump_body
	# shellcheck disable=SC2016  # $(...) is intentionally not expanded locally — see comment above.
	dump_body='cd "/sys/module/'"$module_name"'/sections" 2>/dev/null && for f in $(ls -A 2>/dev/null); do [ -r "$f" ] && printf "%s %s\n" "$f" "$(cat "$f")"; done'

	local deadline=$((SECONDS + insmod_wait_secs))
	local tmp
	tmp="$(mktemp)"
	while ((SECONDS < deadline)); do
		if lab_ssh_sudo "sh -c '$dump_body'" > "$tmp" 2>/dev/null; then
			local text_addr
			text_addr="$(awk '$1 == ".text" { print $2 }' "$tmp")"
			if [[ -n "$text_addr" ]]; then
				local cmd="add-symbol-file $artifact $text_addr"
				while read -r sec addr; do
					[[ "$sec" != ".text" && -n "$addr" ]] && cmd+=" -s $sec $addr"
				done < "$tmp"
				{
					echo "$cmd"
					printf 'echo loaded %s module symbols for %s\\n\n' "$module_name" "$target"
				} > "$symbols_file"
				rm -f "$tmp"
				echo "wrote $symbols_file"
				return 0
			fi
		fi
		# No explicit sleep — each SSH round-trip already takes 0.3-1s, which
		# is the right polling cadence.
	done

	rm -f "$tmp"
	echo "timeout: /sys/module/$module_name/sections/.text did not appear within ${insmod_wait_secs}s"
	echo "remote insmod.log (empty = insmod produced no output; module may still have failed to load):"
	lab_ssh "cat '$LAB_REMOTE_DIR/insmod.log' 2>/dev/null || true" | sed 's/^/  /'
	echo "hint: ssh into the target and try the load by hand:"
	echo "  ssh $LAB_SSH_TARGET sudo insmod $remote_module"
	echo "  ssh $LAB_SSH_TARGET sudo dmesg | tail -40"
	echo "  ssh $LAB_SSH_TARGET ls -la /sys/module/$module_name/sections/ 2>/dev/null"
	return 1
}

if load_and_discover_symbols > "$loader_log" 2>&1; then
	tail -1 "$loader_log"
else
	echo "module load / symbol discovery failed (full log: $loader_log):"
	sed 's/^/  /' "$loader_log"
	exit 1
fi

# --- Build the GDB init files --------------------------------------------
#
# If the kernel source has been synced (scripts/01 --debug-symbols + scripts/02),
# discover Ubuntu's build-time source prefix from vmlinux so GDB can remap
# DWARF references to our local copy. We ask addr2line where `start_kernel`
# lives — the path is always <build-prefix>/init/main.c, so stripping the
# known suffix yields the prefix.
kernel_substitute_line=""
kernel_directory_line=""
kernel_src_link="$cache_dir/source"
if [[ -L "$kernel_src_link" || -d "$kernel_src_link" ]]; then
	kernel_src_root="$(readlink -f "$kernel_src_link")"
	kernel_directory_line="directory $kernel_src_root"
	if command -v nm >/dev/null 2>&1 && command -v addr2line >/dev/null 2>&1; then
		# `|| true` because pipefail + SIGPIPE: nm dumps every vmlinux
		# symbol, awk's `exit` after the first match closes the pipe and nm
		# gets SIGPIPE on its next write. We still capture awk's output.
		sym_addr="$(nm "$vmlinux" 2>/dev/null | awk 'NF==3 && $3=="start_kernel" {print $1; exit}' || true)"
		if [[ -n "$sym_addr" ]]; then
			sym_loc="$(addr2line -e "$vmlinux" "$sym_addr" 2>/dev/null | head -1 | cut -d: -f1 || true)"
			build_prefix="${sym_loc%/init/main.c}"
			if [[ -n "$build_prefix" && "$build_prefix" != "$sym_loc" ]]; then
				kernel_substitute_line="set substitute-path $build_prefix $kernel_src_root"
				echo "kernel source mapping: $build_prefix -> $kernel_src_root"
			else
				echo "warning: addr2line returned unexpected location for start_kernel: $sym_loc"
			fi
		else
			echo "warning: could not find start_kernel in vmlinux; kernel step-into will show disassembly"
		fi
	fi
else
	echo "note: no kernel source synced; kernel step-into will show disassembly"
	echo "      to enable: scripts/01-... --debug-symbols && scripts/02-... $target"
fi

{
	cat <<EOF
set confirm off
set pagination off
set breakpoint pending on
set mi-async on
set print pretty on
set print thread-events off
set disassemble-next-line on
set tcp connect-timeout 60
set remotetimeout 60
set architecture i386:x86-64
set substitute-path $intermediate_dir $module_dir
directory $module_dir
EOF
	[[ -n "$kernel_substitute_line" ]] && printf '%s\n' "$kernel_substitute_line"
	[[ -n "$kernel_directory_line" ]] && printf '%s\n' "$kernel_directory_line"
	cat <<EOF
symbol-file $vmlinux
target remote $debug_endpoint
source $symbols_file
EOF
} > "$gdb_file"

# Native Debug ("type": "gdb") and cppdbg with miDebuggerServerAddress have
# already called `target remote` and loaded the executable by the time they
# source our script, so commands that touch global gdb state error with
# "Cannot change this setting while the inferior is running". Strip them.
grep -vE '^(target remote |set mi-async |set target-async |set tcp connect-timeout |set remotetimeout |set architecture |symbol-file )' \
	"$gdb_file" > "$gdb_attached_file"

ln -sfn "$target-$debug_method.gdb" "$gdb_dir/current-debug.gdb"
ln -sfn "$target-$debug_method-attached.gdb" "$gdb_dir/current-debug-attached.gdb"
ln -sfn "../.kernel-cache/$target/vmlinux" "$gdb_dir/current-vmlinux"

echo
echo "ready. GDB endpoint: $debug_endpoint"
echo "  gdb script:  $gdb_file"
echo "  loader log:  $loader_log"
echo "next: F5 in VS Code (Kernel: cppdbg) — or: gdb -tui $vmlinux -x $gdb_file"
