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
rsync_bin="${RSYNC_BIN:-rsync}"
sshpass_bin="${SSHPASS_BIN:-sshpass}"
ssh_host="$(cfg SSH_HOST)"
ssh_port="$(cfg SSH_PORT)"
ssh_user="$(cfg SSH_USER)"
ssh_pass="$(cfg SSH_PASS)"
sudo_pass="$(cfg SUDO_PASS)"
ssh_port="${ssh_port:-22}"
sudo_pass="${sudo_pass:-$ssh_pass}"
sudo_pass_b64="$(printf '%s' "$sudo_pass" | base64 -w0)"

[[ -n "$ssh_host" && -n "$ssh_user" ]] || {
	echo "missing ${prefix}_SSH_HOST or ${prefix}_SSH_USER in lab.local.env" >&2
	exit 1
}

if [[ -n "$ssh_pass" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
	echo "ssh password is configured, but $sshpass_bin is not installed" >&2
	echo "install it in WSL: sudo apt-get install -y sshpass" >&2
	exit 1
fi

ssh_target="$ssh_user@$ssh_host"
ssh_cmd=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port" "$ssh_target")
ssh_transport=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port")
rsync_rsh="$ssh_bin -o StrictHostKeyChecking=accept-new -p $ssh_port"
if [[ -n "$ssh_pass" ]]; then
	ssh_cmd=("$sshpass_bin" -e "${ssh_cmd[@]}")
	ssh_transport=("$sshpass_bin" -e "${ssh_transport[@]}")
	rsync_rsh="$sshpass_bin -e $ssh_bin -o StrictHostKeyChecking=accept-new -p $ssh_port"
fi

remote_sudo_prefix() {
	if [[ -n "$sudo_pass_b64" ]]; then
		printf "printf '%%s\\n' \"\$(printf '%%s' '%s' | base64 -d)\" | sudo -S " "$sudo_pass_b64"
	else
		printf "sudo "
	fi
}

apt_update() {
	sudo apt-get \
		-o Acquire::Retries=3 \
		-o Acquire::http::Timeout=20 \
		-o Acquire::https::Timeout=20 \
		update
}

apt_install() {
	sudo apt-get \
		-o Acquire::Retries=3 \
		-o Acquire::http::Timeout=20 \
		-o Acquire::https::Timeout=20 \
		install -y "$@"
}

echo "installing/validating WSL kernel-module build packages"
apt_update
apt_install \
	bc \
	bison \
	build-essential \
	dwarves \
	flex \
	gdb \
	libelf-dev \
	libssl-dev \
	openssh-client \
	rsync \
	sshpass

kernel="$(SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "uname -r")"
cache_dir="$repo_root/.kernel-cache/$target"
build_dir="$cache_dir/build"
usr_src_dir="$cache_dir/usr-src"
remote_vmlinux="/usr/lib/debug/boot/vmlinux-$kernel"

mkdir -p "$cache_dir" "$usr_src_dir"

echo "target $target is currently running kernel $kernel"
echo "discovering target kernel header layout"
build_real="$(SSHPASS="$ssh_pass" "${ssh_cmd[@]}" \
	"readlink -f '/lib/modules/$kernel/build'")"
if ! SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "test -d '$build_real'"; then
	echo "missing target build directory: $build_real" >&2
	echo "run scripts/01-provision-target.sh $target first" >&2
	exit 1
fi

mapfile -t remote_header_dirs < <(SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "bash -s" <<REMOTE
set -euo pipefail
kernel='$kernel'
build_real='$build_real'
printf '%s\n' "\$build_real"

if [[ -e "/lib/modules/\$kernel/source" ]]; then
	source_real="\$(readlink -f "/lib/modules/\$kernel/source")"
	[[ -d "\$source_real" ]] && printf '%s\n' "\$source_real"
fi

base="\${kernel%-generic}"
base="\${base%-lowlatency}"
for d in "/usr/src/linux-headers-\$base" "/usr/src/linux-source-\$base"; do
	[[ -d "\$d" ]] && printf '%s\n' "\$d"
done
REMOTE
)

sync_header_dir() {
	local remote_dir="$1"
	local name
	local dest

	name="$(basename "$remote_dir")"
	dest="$usr_src_dir/$name"

	echo "syncing $remote_dir -> $dest"
	# Preserve symlinks inside Ubuntu's kernel header trees. Some optional
	# symlinks, such as rust support links, may be dangling and are harmless for
	# external C module builds.
	SSHPASS="$ssh_pass" "$rsync_bin" -a --delete -e "$rsync_rsh" \
		"$ssh_target:$remote_dir/" "$dest/"
}

printf '%s\n' "${remote_header_dirs[@]}" | awk 'NF && !seen[$0]++' |
while IFS= read -r remote_dir; do
	sync_header_dir "$remote_dir"
done

build_name="$(basename "$build_real")"
rm -rf "$build_dir"
ln -s "usr-src/$build_name" "$build_dir"

if [[ ! -f "$build_dir/Makefile" ]]; then
	echo "synced build tree is missing Makefile: $build_dir" >&2
	exit 1
fi

echo "checking vmlinux debug image"
remote_sudo="$(remote_sudo_prefix)"
if SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "${remote_sudo}test -r '$remote_vmlinux'"; then
	echo "copying $remote_vmlinux"
	SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "${remote_sudo}cat '$remote_vmlinux'" > "$cache_dir/vmlinux"
else
	rm -f "$cache_dir/vmlinux"
	echo "warning: missing readable $remote_vmlinux on target" >&2
	echo "module builds can still work, but VS Code KGDB source debugging needs it" >&2
	echo "run scripts/01-provision-target.sh $target --debug-symbols to install it" >&2
fi

printf '%s\n' "$kernel" > "$cache_dir/kernel.release"
printf '%s\n' "$build_real" > "$cache_dir/remote.build.path"
printf '%s\n' "${remote_header_dirs[@]}" > "$cache_dir/remote.header.paths"
ln -sfn "$target" "$repo_root/.kernel-cache/current"

echo "cached $target kernel $kernel in $cache_dir"
echo "local KDIR: $build_dir"
echo "current IntelliSense target: $target"
