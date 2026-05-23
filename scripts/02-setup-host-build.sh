#!/usr/bin/env bash
set -euo pipefail

target="${1:-}"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$repo_root/scripts/lib/common.sh"
validate_target "$target" "usage: $0 <target>"
env_file="$repo_root/lab.local.env"
[[ -f "$env_file" ]] || die "missing $env_file; copy lab.example.env to lab.local.env and edit it"
# shellcheck source=/dev/null
source "$env_file"
require_debian_host
target_is_configured "$target"

ssh_bin="${SSH_BIN:-ssh}"
rsync_bin="${RSYNC_BIN:-rsync}"
sshpass_bin="${SSHPASS_BIN:-sshpass}"
ssh_host="$(target_require_cfg "$target" SSH_HOST)"
ssh_port="$(target_cfg "$target" SSH_PORT)"
ssh_user="$(target_require_cfg "$target" SSH_USER)"
ssh_pass="$(target_cfg "$target" SSH_PASS)"
sudo_pass="$(target_cfg "$target" SUDO_PASS)"
target_os="$(target_cfg "$target" OS)"
ssh_port="${ssh_port:-22}"
sudo_pass="${sudo_pass:-$ssh_pass}"
sudo_pass_b64="$(printf '%s' "$sudo_pass" | base64 -w0)"
target_os="${target_os:-ubuntu}"

case "$target_os" in
	ubuntu) ;;
	*) die "unsupported TARGET_OS[$target]='$target_os'; only ubuntu targets are implemented" ;;
esac

if [[ -n "$ssh_pass" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
	echo "ssh password is configured, but $sshpass_bin is not installed" >&2
	echo "install it on the build host: sudo apt-get install -y sshpass" >&2
	exit 1
fi

ssh_target="$ssh_user@$ssh_host"
ssh_cmd=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port" "$ssh_target")
rsync_rsh="$ssh_bin -o StrictHostKeyChecking=accept-new -p $ssh_port"
if [[ -n "$ssh_pass" ]]; then
	ssh_cmd=("$sshpass_bin" -e "${ssh_cmd[@]}")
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

echo "installing/validating host kernel-module build packages"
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
for d in "/usr/src/linux-headers-\$base"; do
	[[ -d "\$d" ]] && printf '%s\n' "\$d"
done
REMOTE
)

# Kernel source is discovered separately because it can be either a tarball
# (a single file at /usr/src/linux-source-X.tar.bz2) or a directory (possibly
# containing the tarball inside it, as some Ubuntu releases ship it).
# Classify each match as <path>\t<file|dir> in a single round-trip so the sync
# loop below can stay dumb.
mapfile -t remote_source_entries < <(SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "bash -s" <<'REMOTE'
set -euo pipefail
shopt -s nullglob
seen=()
for p in /usr/src/linux-source-*.tar.* /usr/src/linux-source-*; do
	[[ -e "$p" ]] || continue
	dup=
	for s in "${seen[@]}"; do [[ "$s" == "$p" ]] && dup=1 && break; done
	[[ -n "$dup" ]] && continue
	seen+=("$p")
	if [[ -d "$p" ]]; then printf '%s\tdir\n' "$p"
	elif [[ -f "$p" ]]; then printf '%s\tfile\n' "$p"
	fi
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

sync_remote_path() {
	# Sync either a remote dir (contents synced into $dest/) or a remote file
	# (file synced as $dest). Used for kernel-source paths where the remote
	# layout can be either.
	local remote_path="$1"
	local kind="$2"
	local name
	local dest

	name="$(basename "$remote_path")"
	dest="$usr_src_dir/$name"

	if [[ "$kind" == "dir" ]]; then
		echo "syncing $remote_path/ -> $dest/"
		SSHPASS="$ssh_pass" "$rsync_bin" -a --delete -e "$rsync_rsh" \
			"$ssh_target:$remote_path/" "$dest/"
	else
		echo "syncing $remote_path -> $dest"
		SSHPASS="$ssh_pass" "$rsync_bin" -a -e "$rsync_rsh" \
			"$ssh_target:$remote_path" "$dest"
	fi
}

printf '%s\n' "${remote_header_dirs[@]}" | awk 'NF && !seen[$0]++' |
while IFS= read -r remote_dir; do
	sync_header_dir "$remote_dir"
done

for entry in "${remote_source_entries[@]}"; do
	[[ -z "$entry" ]] && continue
	path="${entry%$'\t'*}"
	kind="${entry##*$'\t'}"
	sync_remote_path "$path" "$kind"
done

build_name="$(basename "$build_real")"
rm -rf "$build_dir"
ln -s "usr-src/$build_name" "$build_dir"

if [[ ! -f "$build_dir/Makefile" ]]; then
	echo "synced build tree is missing Makefile: $build_dir" >&2
	exit 1
fi

# Kernel source: find a usable source root under usr-src/ and point the
# stable `source` symlink at it. Ubuntu has shipped three layouts:
#   1. /usr/src/linux-source-X.tar.bz2          (tarball, no enclosing dir)
#   2. /usr/src/linux-source-X/<source files>   (pre-extracted, files at top)
#   3. /usr/src/linux-source-X/linux-source-X/  (pre-extracted, nested one deep)
# Layout 1 also occurs nested as /usr/src/linux-source-X/linux-source-X.tar.bz2.
#
# Strategy: look for a Makefile (the kernel's top-level marker) at depth ≤ 3
# under usr-src/. If found, that's our source root — symlink directly to it,
# no extraction needed. Otherwise look for a tarball and extract on the host
# into $cache_dir/source-tree/.
#
# Extraction happens on the host, not the target, for two reasons: it avoids
# sudo + tar on the target for what's purely a host-side debug resource, and
# it's self-healing — re-running 02 fixes broken/partial trees without
# needing to touch the target.
source_link="$cache_dir/source"
source_tree="$cache_dir/source-tree"
rm -f "$source_link"

is_kernel_source_root() {
	[[ -f "$1/Makefile" && -d "$1/init" && -f "$1/init/main.c" ]]
}

found_root=""
while IFS= read -r mf; do
	candidate="$(dirname "$mf")"
	if is_kernel_source_root "$candidate"; then
		found_root="$candidate"
		break
	fi
done < <(find "$usr_src_dir" -mindepth 1 -maxdepth 3 -name Makefile -path '*linux-source-*' 2>/dev/null | sort)

if [[ -n "$found_root" ]]; then
	rm -rf "$source_tree"
	rel="${found_root#$cache_dir/}"
	ln -s "$rel" "$source_link"
	echo "kernel source: $source_link -> $rel"
else
	shopt -s nullglob
	tarballs=( "$usr_src_dir"/linux-source-*.tar.* "$usr_src_dir"/linux-source-*/linux-source-*.tar.* )
	shopt -u nullglob
	if [[ ${#tarballs[@]} -gt 0 ]]; then
		tarball="${tarballs[0]}"
		if is_kernel_source_root "$source_tree"; then
			echo "kernel source already extracted at $source_tree"
		else
			echo "extracting $tarball -> $source_tree"
			rm -rf "$source_tree"
			mkdir -p "$source_tree"
			tar -C "$source_tree" --strip-components=1 -xf "$tarball"
		fi
		ln -s source-tree "$source_link"
		echo "kernel source: $source_link -> source-tree (extracted from $(basename "$tarball"))"
	else
		rm -rf "$source_tree"
		echo "no kernel source tarball or extracted tree on target; step-into-kernel will only show disassembly"
		echo "run scripts/01-provision-target.sh $target <method> --debug-symbols to install it"
	fi
fi

echo "checking vmlinux debug image"
remote_sudo="$(remote_sudo_prefix)"
if SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "${remote_sudo}test -r '$remote_vmlinux'"; then
	echo "copying $remote_vmlinux"
	SSHPASS="$ssh_pass" "${ssh_cmd[@]}" "${remote_sudo}cat '$remote_vmlinux'" > "$cache_dir/vmlinux"
else
	rm -f "$cache_dir/vmlinux"
	echo "warning: missing readable $remote_vmlinux on target" >&2
	echo "module builds can still work, but VS Code source debugging needs it" >&2
	echo "run scripts/01-provision-target.sh $target --debug-symbols to install it" >&2
fi

printf '%s\n' "$kernel" > "$cache_dir/kernel.release"
printf '%s\n' "$build_real" > "$cache_dir/remote.build.path"
printf '%s\n' "${remote_header_dirs[@]}" > "$cache_dir/remote.header.paths"
ln -sfn "$target" "$repo_root/.kernel-cache/current"

echo "cached $target kernel $kernel in $cache_dir"
echo "local KDIR: $build_dir"
echo "current IntelliSense target: $target"
