#!/usr/bin/env bash
set -euo pipefail

usage() {
	echo "usage: $0 <desktop|server>" >&2
	exit 2
}

target="${1:-}"
case "$target" in
	desktop|server) ;;
	*) usage ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
env_file="$repo_root/lab.local.env"

if [[ ! -f "$env_file" ]]; then
	echo "missing $env_file; copy lab.example.env to lab.local.env and edit it" >&2
	exit 1
fi

set -a
# shellcheck source=/dev/null
source "$env_file"
set +a

prefix="${target^^}"
cfg() {
	local name="${prefix}_$1"
	printf '%s' "${!name:-}"
}

ssh_bin="${SSH_BIN:-ssh}"
scp_bin="${SCP_BIN:-scp}"
sshpass_bin="${SSHPASS_BIN:-sshpass}"
ssh_host="$(cfg SSH_HOST)"
ssh_port="$(cfg SSH_PORT)"
ssh_user="$(cfg SSH_USER)"
ssh_pass="$(cfg SSH_PASS)"
sudo_pass="$(cfg SUDO_PASS)"
remote_dir="$(cfg REMOTE_DIR)"
kgdb_endpoint="$(cfg KGDB_ENDPOINT)"
debug_delay_ms="${DEBUG_LOAD_DELAY_MS:-5000}"

ssh_port="${ssh_port:-22}"
remote_dir="${remote_dir:-/tmp/small-ko}"
sudo_pass="${sudo_pass:-$ssh_pass}"
sudo_pass_b64="$(printf '%s' "$sudo_pass" | base64 -w0)"

[[ -n "$ssh_host" && -n "$ssh_user" && -n "$kgdb_endpoint" ]] || {
	echo "missing ${prefix}_SSH_HOST, ${prefix}_SSH_USER, or ${prefix}_KGDB_ENDPOINT" >&2
	exit 1
}

if [[ -n "$ssh_pass" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
	echo "ssh password is configured, but $sshpass_bin is not installed" >&2
	echo "install it in WSL: sudo apt-get install -y sshpass" >&2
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
	echo "run scripts/02-setup-wsl-build.sh $target first" >&2
	exit 1
fi

if [[ ! -f "$vmlinux" ]]; then
	echo "missing $vmlinux" >&2
	echo "module builds may work, but VS Code KGDB debugging needs the matching vmlinux" >&2
	echo "install the target's linux-image-*-dbgsym package, then rerun:" >&2
	echo "  scripts/02-setup-wsl-build.sh $target" >&2
	exit 1
fi

kernel="$(<"$kernel_file")"
artifact="$repo_root/build/artifacts/$target/$kernel/hello.ko"
intermediate_dir="$repo_root/build/intermediate/$target/$kernel"

if [[ ! -f "$artifact" ]]; then
	echo "missing $artifact" >&2
	echo "run scripts/03-build-module.sh $target first" >&2
	exit 1
fi

gdb_dir="$repo_root/.gdb"
mkdir -p "$gdb_dir"

ready_file="$gdb_dir/$target.ready"
symbols_file="$gdb_dir/$target-module-symbols.gdb"
gdb_file="$gdb_dir/$target-kgdb.gdb"
loader_log="$gdb_dir/$target-loader.log"
loader_script="$gdb_dir/$target-loader.sh"

rm -f "$ready_file" "$symbols_file" "$loader_log" "$loader_script"

remote_module="$remote_dir/hello.ko"
remote_sudo="$(remote_sudo_prefix)"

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
set substitute-path $intermediate_dir/src $repo_root/module/src
set substitute-path $intermediate_dir/include $repo_root/module/include
set substitute-path $intermediate_dir $repo_root/module
directory $repo_root/module/src
directory $repo_root/module/include
symbol-file $vmlinux
target remote $kgdb_endpoint
source $symbols_file
EOF

{
	printf '#!/usr/bin/env bash\n'
	printf 'set -euo pipefail\n'
	printf 'target=%q\n' "$target"
	printf 'ready_file=%q\n' "$ready_file"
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

echo "loading module on $target and discovering symbols"
SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "${remote_sudo}rmmod hello >/dev/null 2>&1 || true"
SSHPASS="$ssh_pass" "${ssh_cmd[@]}" \
	"nohup ${remote_sudo}insmod '$remote_module' debug_delay_ms='$debug_delay_ms' > '$remote_dir/insmod.log' 2>&1 &"

tmp_sections="$(mktemp)"
trap 'rm -f "$tmp_sections"' EXIT

section_list=".text .data .bss .rodata .init.text .exit.text .text.unlikely .rodata.str1.1 .rodata.str1.8 .init.data .exit.data"
deadline=$((SECONDS + 30))
while ((SECONDS < deadline)); do
	if SSHPASS="$ssh_pass" "${ssh_cmd[@]}" \
		"${remote_sudo}sh -c 'for sec in $section_list; do path=/sys/module/hello/sections/\$sec; if [ -r \"\$path\" ]; then printf \"%s %s\n\" \"\$sec\" \"\$(cat \"\$path\")\"; fi; done'" \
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
				echo "echo loaded hello.ko module symbols for $target\\n"
			} > "$symbols_file"
			echo "wrote module symbols to $symbols_file"
			exit 0
		fi
	fi
	sleep 0.2
done

echo "failed to discover /sys/module/hello/sections/.text before breakpoint"
exit 1
LOADER
} > "$loader_script"
chmod +x "$loader_script"
"$loader_script" > "$loader_log" 2>&1

echo "generated $gdb_file"
echo "loaded module and wrote symbols; log: $loader_log"
