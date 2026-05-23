#!/usr/bin/env bash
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
env_file="$repo_root/lab.local.env"
[[ -f "$env_file" ]] || die "missing $env_file; copy lab.example.env to lab.local.env and edit it"
# shellcheck source=/dev/null
source "$env_file"
target_is_configured "$target"

ssh_bin="${SSH_BIN:-ssh}"
scp_bin="${SCP_BIN:-scp}"
sshpass_bin="${SSHPASS_BIN:-sshpass}"
ssh_host="$(target_require_cfg "$target" SSH_HOST)"
ssh_port="$(target_cfg "$target" SSH_PORT)"
ssh_user="$(target_require_cfg "$target" SSH_USER)"
ssh_pass="$(target_cfg "$target" SSH_PASS)"
sudo_pass="$(target_cfg "$target" SUDO_PASS)"
remote_dir="$(target_cfg "$target" REMOTE_DIR)"
endpoint_key="DEBUG_ENDPOINT_${debug_method^^}"
debug_endpoint="$(target_require_cfg "$target" "$endpoint_key")"
debug_delay_ms="${DEBUG_LOAD_DELAY_MS:-5000}"

ssh_port="${ssh_port:-22}"
remote_dir="${remote_dir:-/tmp/kmod-debug-lab}"
sudo_pass="${sudo_pass:-$ssh_pass}"
sudo_pass_b64="$(printf '%s' "$sudo_pass" | base64 -w0)"

if [[ -n "$ssh_pass" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
	echo "ssh password is configured, but $sshpass_bin is not installed" >&2
	echo "install it on the build host: sudo apt-get install -y sshpass" >&2
	exit 1
fi

ssh_target="$ssh_user@$ssh_host"
ssh_cmd=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port" "$ssh_target")
scp_cmd=("$scp_bin" -o StrictHostKeyChecking=accept-new -P "$ssh_port")
if [[ -n "$ssh_pass" ]]; then
	ssh_cmd=("$sshpass_bin" -e "${ssh_cmd[@]}")
	scp_cmd=("$sshpass_bin" -e "${scp_cmd[@]}")
fi

remote_sudo_prefix() {
	if [[ -n "$sudo_pass_b64" ]]; then
		printf "printf '%%s\\n' \"\$(printf '%%s' '%s' | base64 -d)\" | sudo -S " "$sudo_pass_b64"
	else
		printf "sudo "
	fi
}

cache_dir="$repo_root/.kernel-cache/$target"
kernel_file="$cache_dir/kernel.release"
vmlinux="$cache_dir/vmlinux"

if [[ ! -f "$kernel_file" ]]; then
	echo "missing kernel cache for $target" >&2
	echo "run scripts/02-setup-host-build.sh $target first" >&2
	exit 1
fi

if [[ ! -f "$vmlinux" ]]; then
	echo "missing $vmlinux" >&2
	echo "module builds may work, but VS Code source debugging needs the matching vmlinux" >&2
	echo "install the target's linux-image-*-dbgsym package, then rerun:" >&2
	echo "  scripts/02-setup-host-build.sh $target" >&2
	exit 1
fi

kernel="$(<"$kernel_file")"
artifact_dir="$repo_root/build/artifacts/$target/$kernel"
intermediate_dir="$repo_root/build/intermediate/$target/$kernel"
module_dir="$repo_root/module"

mapfile -t artifacts < <(find "$artifact_dir" -maxdepth 1 -name '*.ko' -type f | sort)
if [[ ${#artifacts[@]} -eq 0 ]]; then
	echo "no .ko under $artifact_dir" >&2
	echo "run scripts/03-build-module.sh $target first" >&2
	exit 1
fi
if [[ ${#artifacts[@]} -gt 1 ]]; then
	echo "expected exactly one .ko under $artifact_dir; found:" >&2
	printf '  %s\n' "${artifacts[@]}" >&2
	echo "the lab assumes a single obj-m per build" >&2
	exit 1
fi
artifact="${artifacts[0]}"
module_name="$(basename "$artifact" .ko)"

gdb_dir="$repo_root/.gdb"
mkdir -p "$gdb_dir"

symbols_file="$gdb_dir/$target-$debug_method-module-symbols.gdb"
gdb_file="$gdb_dir/$target-$debug_method.gdb"
loader_log="$gdb_dir/$target-$debug_method-loader.log"
loader_script="$gdb_dir/$target-$debug_method-loader.sh"

rm -f "$symbols_file" "$loader_log" "$loader_script"

remote_module="$remote_dir/$module_name.ko"
remote_sudo="$(remote_sudo_prefix)"

# Kill any local gdb processes that still hold a TCP connection to the debug
# endpoint. Both KGDB's serial bridge and QEMU's gdbstub serve one client at a
# time; leftover gdb processes from previous sessions (zombie bare-gdb
# invocations, half-torn-down VS Code launches, etc.) sit in the endpoint's
# accept queue and block fresh attaches.
debug_host="${debug_endpoint%:*}"
debug_port="${debug_endpoint##*:}"
if command -v ss >/dev/null 2>&1; then
	stale_pid_list=$({ ss -ntp 2>/dev/null \
		| grep -F "$debug_host:$debug_port" \
		| grep -oE 'pid=[0-9]+' \
		| cut -d= -f2 \
		| sort -u; } || true)
	stale_gdb_pids=""
	for pid in $stale_pid_list; do
		if [[ "$(ps -p "$pid" -o comm= 2>/dev/null || true)" == "gdb" ]]; then
			stale_gdb_pids="$stale_gdb_pids $pid"
		fi
	done
	if [[ -n "$stale_gdb_pids" ]]; then
		echo "killing leftover gdb clients on $debug_endpoint:"
		# shellcheck disable=SC2086
		ps -p $stale_gdb_pids -o pid,cmd 2>/dev/null | tail -n +2 | sed 's/^/  /' || true
		# shellcheck disable=SC2086
		kill -9 $stale_gdb_pids 2>/dev/null || true
		sleep 0.3
	fi
fi

echo "uploading $artifact to $ssh_target:$remote_module"
SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "mkdir -p '$remote_dir'"
SSHPASS="$ssh_pass" "${scp_cmd[@]}" "$artifact" "$ssh_target:$remote_module"

cat > "$gdb_file" <<EOF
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
symbol-file $vmlinux
target remote $debug_endpoint
source $symbols_file
EOF

# Trimmed-down variant for IDEs that handle the gdb-side attach themselves
# (Native Debug, cppdbg with miDebuggerServerAddress). The IDE has already
# called `target remote` and loaded the executable, so commands that touch
# global gdb state (mi-async, remote timeouts, architecture override) error
# with "Cannot change this setting while the inferior is running" — drop them.
gdb_attached_file="$gdb_dir/$target-$debug_method-attached.gdb"
grep -vE '^(target remote |set mi-async |set target-async |set tcp connect-timeout |set remotetimeout |set architecture |symbol-file )' "$gdb_file" > "$gdb_attached_file"

ln -sfn "$target-$debug_method.gdb" "$gdb_dir/current-debug.gdb"
ln -sfn "$target-$debug_method-attached.gdb" "$gdb_dir/current-debug-attached.gdb"
ln -sfn "../.kernel-cache/$target/vmlinux" "$gdb_dir/current-vmlinux"

{
	printf '#!/usr/bin/env bash\n'
	printf 'set -euo pipefail\n'
	printf 'target=%q\n' "$target"
	printf 'module_name=%q\n' "$module_name"
	printf 'symbols_file=%q\n' "$symbols_file"
	printf 'artifact=%q\n' "$artifact"
	printf 'ssh_bin=%q\n' "$ssh_bin"
	printf 'sshpass_bin=%q\n' "$sshpass_bin"
	printf 'ssh_pass=%q\n' "$ssh_pass"
	printf 'ssh_port=%q\n' "$ssh_port"
	printf 'ssh_target=%q\n' "$ssh_target"
	printf 'sudo_pass_b64=%q\n' "$sudo_pass_b64"
	printf 'remote_module=%q\n' "$remote_module"
	printf 'remote_dir=%q\n' "$remote_dir"
	printf 'debug_delay_ms=%q\n' "$debug_delay_ms"
	cat <<'LOADER'

remote_sudo_prefix() {
	if [[ -n "$sudo_pass_b64" ]]; then
		printf "printf '%%s\\n' \"\$(printf '%%s' '%s' | base64 -d)\" | sudo -S " "$sudo_pass_b64"
	else
		printf "sudo "
	fi
}

ssh_cmd=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port" "$ssh_target")
if [[ -n "$ssh_pass" ]]; then
	ssh_cmd=("$sshpass_bin" -e "${ssh_cmd[@]}")
fi
remote_sudo="$(remote_sudo_prefix)"

echo "loading $module_name on $target and discovering symbols"
SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "${remote_sudo}rmmod '$module_name' >/dev/null 2>&1 || true"

# debug_delay_ms is the lab's convention for "sleep this long in module_init so
# the host has time to attach GDB and discover sections". Modules that declare
# it as a module_param accept the kv argument; modules that don't will reject
# insmod with -EINVAL on the unknown parameter. We try with the parameter and
# fall back to a plain insmod, inside a single sh -c so the || chain runs
# inside one backgrounded process.
SSHPASS="$ssh_pass" "${ssh_cmd[@]}" \
	"nohup ${remote_sudo}sh -c 'insmod \"$remote_module\" debug_delay_ms=\"$debug_delay_ms\" 2>/dev/null || insmod \"$remote_module\"' > '$remote_dir/insmod.log' 2>&1 &"

tmp_sections="$(mktemp)"
trap 'rm -f "$tmp_sections"' EXIT

section_list=".text .data .bss .rodata .init.text .exit.text .text.unlikely .rodata.str1.1 .rodata.str1.8 .init.data .exit.data"
deadline=$((SECONDS + 30))
while ((SECONDS < deadline)); do
	if SSHPASS="$ssh_pass" "${ssh_cmd[@]}" \
		"${remote_sudo}sh -c 'for sec in $section_list; do path=/sys/module/$module_name/sections/\$sec; if [ -r \"\$path\" ]; then printf \"%s %s\n\" \"\$sec\" \"\$(cat \"\$path\")\"; fi; done'" \
		> "$tmp_sections"; then
		text_addr="$(awk '$1 == ".text" { print $2 }' "$tmp_sections")"
		if [[ -n "$text_addr" ]]; then
			cmd="add-symbol-file $artifact $text_addr"
			while read -r sec addr; do
				if [[ "$sec" != ".text" && -n "$addr" ]]; then
					cmd="$cmd -s $sec $addr"
				fi
			done < "$tmp_sections"
			{
				echo "$cmd"
				echo "echo loaded $module_name module symbols for $target\\n"
			} > "$symbols_file"
			echo "wrote module symbols to $symbols_file"
			exit 0
		fi
	fi
	sleep 0.2
done

echo "failed to discover /sys/module/$module_name/sections/.text within 30s"
exit 1
LOADER
} > "$loader_script"
chmod +x "$loader_script"
"$loader_script" > "$loader_log" 2>&1

echo "generated $gdb_file"
echo "loaded $module_name and wrote symbols; log: $loader_log"
