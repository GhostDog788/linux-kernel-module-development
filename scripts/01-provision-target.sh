#!/usr/bin/env bash
# Provision a target VM for kernel module debugging.
#
# Target-side setup: install kernel headers (so the host build can sync them),
# optionally install matching vmlinux debug image + kernel source for
# step-into-kernel, and update the guest's GRUB command line with the boot
# args this lab needs (nokaslr always; kgdboc + sysrq for the kgdb method).
#
# Reboot the target after this script completes so the new boot args take
# effect. The script itself does not reboot — staying out of the user's way
# matters for VMs that are reverted from snapshots and shouldn't be touched.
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

env_file="$(lab_env_file "$repo_root")"
# shellcheck source=/dev/null
source "$env_file"
lab_load_target "$target"

target_os="$(target_cfg "$target" OS)"
kgdb_tty="$(target_cfg "$target" KGDB_TTY)"
kgdb_baud="$(target_cfg "$target" KGDB_BAUD)"
target_os="${target_os:-ubuntu}"
kgdb_tty="${kgdb_tty:-ttyS0}"
kgdb_baud="${kgdb_baud:-115200}"

case "$target_os" in
	ubuntu) ;;
	*) die "unsupported TARGET_OS[$target]='$target_os'; only ubuntu targets are implemented" ;;
esac

symbols_blurb="${symbols:+, with debug symbols}"
echo "provisioning $target at $LAB_SSH_TARGET:$LAB_SSH_PORT (debug method: $debug_method$symbols_blurb)"
lab_check_connection

SSHPASS="$LAB_SSH_PASS" "${LAB_SSH_CMD[@]}" -t "$LAB_SSH_TARGET" \
	"TARGET_OS='$target_os' DEBUG_METHOD='$debug_method' KGDB_TTY='$kgdb_tty' KGDB_BAUD='$kgdb_baud' INSTALL_DEBUG_SYMBOLS='$symbols' SUDO_PASS_B64='$LAB_SUDO_PASS_B64' DEBUG_MAXCPUS='${DEBUG_MAXCPUS:-}' bash -s" <<'REMOTE'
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
	sudo_run apt-get \
		-o Acquire::Retries=3 \
		-o Acquire::http::Timeout=20 \
		-o Acquire::https::Timeout=20 \
		"$@"
}

. /etc/os-release
kernel="$(uname -r)"
codename="${VERSION_CODENAME:-noble}"
[[ "${TARGET_OS:-ubuntu}" == "ubuntu" ]] || { echo "unsupported target OS: ${TARGET_OS:-}" >&2; exit 1; }
[[ "${ID:-}" == "ubuntu" ]] || { echo "target is not Ubuntu (os-release ID=$ID); only ubuntu targets are implemented" >&2; exit 1; }
sudo_auth

echo "[1/3] installing kernel headers for running kernel $kernel"
apt_retry update
apt_retry install -y "linux-headers-$kernel" rsync
[[ -d "/lib/modules/$kernel/build" ]] ||
	{ echo "missing /lib/modules/$kernel/build after installing headers; check apt output above" >&2; exit 1; }

if [[ "$INSTALL_DEBUG_SYMBOLS" == "--debug-symbols" ]]; then
	echo "[2/3] installing vmlinux debug image + kernel source for step-into-kernel"
	vmlinux="/usr/lib/debug/boot/vmlinux-$kernel"
	if [[ ! -r "$vmlinux" ]]; then
		apt_retry install -y ubuntu-dbgsym-keyring
		cat <<EOF | sudo_run tee /etc/apt/sources.list.d/ddebs.list >/dev/null
deb http://ddebs.ubuntu.com $codename main restricted universe multiverse
deb http://ddebs.ubuntu.com ${codename}-updates main restricted universe multiverse
EOF
		sudo_run apt-get clean
		apt_retry update
		apt_retry install -y "linux-image-${kernel}-dbgsym" ||
			apt_retry install -y "linux-image-unsigned-${kernel}-dbgsym" ||
			{ echo "failed to install debug symbols for $kernel; retry later if ddebs.ubuntu.com is returning 503" >&2; exit 1; }
	fi
	[[ -r "$vmlinux" ]] || echo "warning: $vmlinux still missing after install; kernel source debugging will be unavailable"

	# Kernel source. Try the major.minor.patch-suffixed package first
	# (e.g. linux-source-6.8.0); fall back to the unversioned meta-package.
	# Extraction is deferred to script 02 — the host has more incentive to
	# extract (it's where GDB lives) and doing it there avoids requiring
	# sudo + tar on the target.
	short_kver="$(printf '%s' "$kernel" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)"
	src_pkg=""
	for candidate in "linux-source-$short_kver" "linux-source"; do
		[[ -z "$candidate" || "$candidate" == "linux-source-" ]] && continue
		if apt_retry install -y "$candidate"; then
			src_pkg="$candidate"
			break
		fi
	done
	if [[ -z "$src_pkg" ]]; then
		echo "warning: could not install a linux-source package; step-into-kernel will only show disassembly" >&2
	elif ls -1 /usr/src/linux-source-*.tar.* /usr/src/linux-source-*/linux-source-*.tar.* 2>/dev/null | head -1 >/dev/null; then
		echo "       kernel source tarball is in /usr/src on the target; script 02 will sync and extract it"
	else
		echo "warning: $src_pkg installed but no linux-source tarball found under /usr/src/" >&2
	fi
else
	echo "[2/3] skipping debug symbols (pass --debug-symbols to enable step-into-kernel)"
fi

echo "[3/3] updating GRUB command line"
grub_file=/etc/default/grub
current="$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\{0,1\}\([^"]*\)"\{0,1\}/\1/p' "$grub_file" | head -1)"
# Strip any prior values for the keys we manage so reruns with changed values
# replace rather than append. kgdboc and sysrq_always_enabled are stripped
# even when switching to qemu mode so they go away.
current="$(printf '%s' "$current" | sed -E 's/(^| )(kgdboc=|maxcpus=|sysrq_always_enabled=)[^ ]*//g; s/  */ /g; s/^ +//; s/ +$//')"

# nokaslr is required in both modes so vmlinux symbols line up with running
# addresses. kgdb mode also needs an in-kernel debugger channel (kgdboc) and
# sysrq enabled so users can trigger a halt with `echo g > /proc/sysrq-trigger`
# — there is no kgdb_breakpoint() call in any user module to halt on insmod.
# qemu mode skips both: the hypervisor stub halts the vCPU directly.
args=("nokaslr")
if [[ "$DEBUG_METHOD" == "kgdb" ]]; then
	args+=("kgdboc=${KGDB_TTY},${KGDB_BAUD}" "sysrq_always_enabled=1")
fi
if [[ -n "${DEBUG_MAXCPUS:-}" ]]; then
	args+=("maxcpus=${DEBUG_MAXCPUS}")
fi
for arg in "${args[@]}"; do
	case " $current " in *" $arg "*) ;; *) current="${current:+$current }$arg" ;; esac
done

sudo_run cp "$grub_file" "$grub_file.kmod-debug-lab.$(date +%Y%m%d%H%M%S).bak"
if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub_file"; then
	sudo_run sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$current\"|" "$grub_file"
else
	echo "GRUB_CMDLINE_LINUX_DEFAULT=\"$current\"" | sudo_run tee -a "$grub_file" >/dev/null
fi
sudo_run update-grub

echo
echo "done. reboot the target VM before debugging."
echo "  boot args: $current"
REMOTE

echo
echo "provisioning complete; reboot the $target VM, then run:"
echo "  scripts/02-setup-host-build.sh $target"
