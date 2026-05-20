#!/usr/bin/env bash
set -euo pipefail

target="${1:-}"
symbols="${2:-}"
case "$target" in desktop|server) ;; *) echo "usage: $0 <desktop|server> [--debug-symbols]" >&2; exit 2 ;; esac
case "$symbols" in ""|--debug-symbols) ;; *) echo "usage: $0 <desktop|server> [--debug-symbols]" >&2; exit 2 ;; esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
env_file="$repo_root/lab.local.env"
[[ -f "$env_file" ]] || { echo "missing $env_file; copy lab.example.env first" >&2; exit 1; }

set -a
# shellcheck source=/dev/null
source "$env_file"
set +a

prefix="${target^^}"
cfg() { local name="${prefix}_$1"; printf '%s' "${!name:-}"; }

ssh_bin="${SSH_BIN:-ssh}"
sshpass_bin="${SSHPASS_BIN:-sshpass}"
ssh_host="$(cfg SSH_HOST)"
ssh_port="$(cfg SSH_PORT)"
ssh_user="$(cfg SSH_USER)"
ssh_pass="$(cfg SSH_PASS)"
sudo_pass="$(cfg SUDO_PASS)"
kgdb_tty="$(cfg KGDB_TTY)"
kgdb_baud="$(cfg KGDB_BAUD)"

[[ -n "$ssh_host" && -n "$ssh_user" ]] || {
	echo "missing ${prefix}_SSH_HOST or ${prefix}_SSH_USER in lab.local.env" >&2
	exit 1
}

ssh_port="${ssh_port:-22}"
kgdb_tty="${kgdb_tty:-ttyS0}"
kgdb_baud="${kgdb_baud:-115200}"
sudo_pass="${sudo_pass:-$ssh_pass}"
sudo_pass_b64="$(printf '%s' "$sudo_pass" | base64 -w0)"

if [[ -n "$ssh_pass" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
	echo "ssh password is configured, but $sshpass_bin is not installed" >&2
	echo "install it in WSL: sudo apt-get install -y sshpass" >&2
	exit 1
fi

ssh_cmd=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$ssh_port")
if [[ -n "$ssh_pass" ]]; then
	ssh_cmd=("$sshpass_bin" -e "${ssh_cmd[@]}")
fi

echo "provisioning $target at $ssh_user@$ssh_host:$ssh_port"

SSHPASS="$ssh_pass" "${ssh_cmd[@]}" -t "$ssh_user@$ssh_host" \
	"KGDB_TTY='$kgdb_tty' KGDB_BAUD='$kgdb_baud' INSTALL_DEBUG_SYMBOLS='$symbols' SUDO_PASS_B64='$sudo_pass_b64' bash -s" <<'REMOTE'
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
if [[ "$INSTALL_DEBUG_SYMBOLS" == "--debug-symbols" && ! -r "$vmlinux" ]]; then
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
[[ -r "$vmlinux" ]] || echo "note: $vmlinux is missing; F5 KGDB source debugging may need it"

grub_file=/etc/default/grub
current="$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\{0,1\}\([^"]*\)"\{0,1\}/\1/p' "$grub_file" | head -1)"
for arg in "kgdboc=${KGDB_TTY},${KGDB_BAUD}" "nokaslr" "sysrq_always_enabled=1"; do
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
