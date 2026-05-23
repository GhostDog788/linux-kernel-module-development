#!/usr/bin/env bash
set -euo pipefail

usage() {
	echo "usage: $0 <target> <kgdb|qemu> [--debug-symbols]" >&2
	exit 2
}

target="${1:-}"
debug_method="${2:-}"
symbols="${3:-}"
case "$debug_method" in kgdb|qemu) ;; *) usage ;; esac
case "$symbols" in ""|--debug-symbols) ;; *) usage ;; esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$repo_root/scripts/lib/common.sh"
validate_target "$target" "usage: $0 <target> <kgdb|qemu> [--debug-symbols]"
env_file="$repo_root/lab.local.env"
[[ -f "$env_file" ]] || die "missing $env_file; copy lab.example.env to lab.local.env and edit it"
# shellcheck source=/dev/null
source "$env_file"
target_is_configured "$target"

ssh_bin="${SSH_BIN:-ssh}"
sshpass_bin="${SSHPASS_BIN:-sshpass}"
ssh_host="$(target_require_cfg "$target" SSH_HOST)"
ssh_port="$(target_cfg "$target" SSH_PORT)"
ssh_user="$(target_require_cfg "$target" SSH_USER)"
ssh_pass="$(target_cfg "$target" SSH_PASS)"
sudo_pass="$(target_cfg "$target" SUDO_PASS)"
target_os="$(target_cfg "$target" OS)"
kgdb_tty="$(target_cfg "$target" KGDB_TTY)"
kgdb_baud="$(target_cfg "$target" KGDB_BAUD)"

ssh_port="${ssh_port:-22}"
target_os="${target_os:-ubuntu}"
kgdb_tty="${kgdb_tty:-ttyS0}"
kgdb_baud="${kgdb_baud:-115200}"
sudo_pass="${sudo_pass:-$ssh_pass}"
sudo_pass_b64="$(printf '%s' "$sudo_pass" | base64 -w0)"

case "$target_os" in
	ubuntu) ;;
	*) die "unsupported TARGET_OS[$target]='$target_os'; only ubuntu targets are implemented" ;;
esac

if [[ -n "$ssh_pass" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
	echo "ssh password is configured, but $sshpass_bin is not installed" >&2
	echo "install it on the build host: sudo apt-get install -y sshpass" >&2
	exit 1
fi

ssh_cmd=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port")
if [[ -n "$ssh_pass" ]]; then
	ssh_cmd=("$sshpass_bin" -e "${ssh_cmd[@]}")
fi

echo "provisioning $target at $ssh_user@$ssh_host:$ssh_port (debug method: $debug_method)"

SSHPASS="$ssh_pass" "${ssh_cmd[@]}" -t "$ssh_user@$ssh_host" \
	"TARGET_OS='$target_os' DEBUG_METHOD='$debug_method' KGDB_TTY='$kgdb_tty' KGDB_BAUD='$kgdb_baud' INSTALL_DEBUG_SYMBOLS='$symbols' SUDO_PASS_B64='$sudo_pass_b64' DEBUG_MAXCPUS='${DEBUG_MAXCPUS:-}' bash -s" <<'REMOTE'
set -euo pipefail

sudo_run() {
	sudo "$@"
}

sudo_auth() {
	if [[ -n "${SUDO_PASS_B64:-}" ]]; then
		printf '%s\n' "$(printf '%s' "$SUDO_PASS_B64" | base64 -d)" | sudo -S -v
	else
		sudo -v
	fi
}

apt_retry() {
	sudo_run apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=20 "$@"
}

. /etc/os-release
kernel="$(uname -r)"
codename="${VERSION_CODENAME:-noble}"
[[ "${TARGET_OS:-ubuntu}" == "ubuntu" ]] || { echo "unsupported target OS: ${TARGET_OS:-}" >&2; exit 1; }
[[ "${ID:-}" == "ubuntu" ]] || { echo "target is not Ubuntu" >&2; exit 1; }
sudo_auth

echo "installing packages for running kernel $kernel"
apt_retry update
apt_retry install -y linux-headers-"$kernel" rsync
[[ -d "/lib/modules/$kernel/build" ]] || {
	echo "missing /lib/modules/$kernel/build after installing headers" >&2
	exit 1
}

vmlinux="/usr/lib/debug/boot/vmlinux-${kernel}"
if [[ "$INSTALL_DEBUG_SYMBOLS" == "--debug-symbols" ]]; then
	if [[ ! -r "$vmlinux" ]]; then
		apt_retry install -y ubuntu-dbgsym-keyring
		cat <<EOF | sudo_run tee /etc/apt/sources.list.d/ddebs.list >/dev/null
deb http://ddebs.ubuntu.com ${codename} main restricted universe multiverse
deb http://ddebs.ubuntu.com ${codename}-updates main restricted universe multiverse
EOF
		sudo_run apt-get clean
		apt_retry update
		apt_retry install -y "linux-image-${kernel}-dbgsym" ||
			apt_retry install -y "linux-image-unsigned-${kernel}-dbgsym" || {
				echo "failed to install debug symbols for $kernel" >&2
				echo "retry later if ddebs.ubuntu.com is returning 503" >&2
				exit 1
			}
	fi

	# Kernel source. Ubuntu's linux-source-<major.minor.patch> package drops a
	# tarball under /usr/src/. We don't extract on the target — script 02
	# rsyncs the tarball back to the host and extracts there, so the target
	# stays unmodified beyond the package install. With the source available
	# locally, GDB can step into kernel functions instead of just
	# disassembling them.
	short_kver="$(printf '%s' "$kernel" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)"
	src_pkg=""
	for candidate in "linux-source-${short_kver}" "linux-source"; do
		[[ -z "$candidate" || "$candidate" == "linux-source-" ]] && continue
		if apt_retry install -y "$candidate"; then
			src_pkg="$candidate"
			break
		fi
	done
	if [[ -z "$src_pkg" ]]; then
		echo "warning: could not install a linux-source package; step-into-kernel won't have source files" >&2
	else
		# Confirm the tarball is somewhere on disk for script 02 to find.
		# Ubuntu has shipped both /usr/src/linux-source-X.tar.bz2 and
		# /usr/src/linux-source-X/linux-source-X.tar.bz2 layouts over time —
		# we accept either.
		if ls -1 /usr/src/linux-source-*.tar.* /usr/src/linux-source-*/linux-source-*.tar.* 2>/dev/null | head -1 >/dev/null; then
			echo "kernel source tarball is in /usr/src on the target; script 02 will sync and extract on the host"
		else
			echo "warning: $src_pkg installed but no linux-source tarball found under /usr/src/" >&2
		fi
	fi
fi
[[ -r "$vmlinux" ]] || echo "note: $vmlinux is missing; VS Code source debugging may need it"

grub_file=/etc/default/grub
current="$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\{0,1\}\([^"]*\)"\{0,1\}/\1/p' "$grub_file" | head -1)"
# Strip any prior values for the keys we manage so reruns with changed values
# replace rather than append. kgdboc and sysrq_always_enabled are also stripped
# so switching from kgdb to qemu mode removes them.
current="$(printf '%s' "$current" | sed -E 's/(^| )(kgdboc=|maxcpus=|sysrq_always_enabled=)[^ ]*//g; s/  */ /g; s/^ +//; s/ +$//')"

# nokaslr is required in both modes so vmlinux symbols line up with running addresses.
args=("nokaslr")

# kgdb mode also needs an in-kernel debugger channel (kgdboc) and sysrq enabled
# so users can trigger a halt with "echo g > /proc/sysrq-trigger" — there is no
# longer a kgdb_breakpoint() in the module to halt on insmod. qemu mode skips
# both: the hypervisor stub halts the vCPU directly.
if [[ "$DEBUG_METHOD" == "kgdb" ]]; then
	args+=("kgdboc=${KGDB_TTY},${KGDB_BAUD}" "sysrq_always_enabled=1")
fi

if [[ -n "${DEBUG_MAXCPUS:-}" ]]; then
	args+=("maxcpus=${DEBUG_MAXCPUS}")
fi
for arg in "${args[@]}"; do
	case " $current " in *" $arg "*) ;; *) current="${current:+$current }$arg" ;; esac
done

sudo_run cp "$grub_file" "$grub_file.small-ko.$(date +%Y%m%d%H%M%S).bak"
if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub_file"; then
	sudo_run sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$current\"|" "$grub_file"
else
	echo "GRUB_CMDLINE_LINUX_DEFAULT=\"$current\"" | sudo_run tee -a "$grub_file" >/dev/null
fi
sudo_run update-grub

echo "done. reboot the VM before debugging. boot args: $current"
REMOTE
