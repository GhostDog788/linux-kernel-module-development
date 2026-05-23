#!/usr/bin/env bash
# scripts/lib/common.sh — shared helpers sourced by every numbered script.
#
# Naming:
#   die, validate_target, target_*    bare functions; no global state required.
#   lab_*                             higher-level helpers; rely on globals
#                                     populated by `lab_load_target`.
#   LAB_*                             globals populated by `lab_load_target`.
#                                     Scripts should call lab_ssh / lab_scp_to
#                                     / lab_rsync_from rather than touching
#                                     the underlying ssh/scp/sshpass binaries.
#
# Sourcing this file is side-effect-free. State is created when a script
# calls `lab_load_target <target>` after sourcing `lab.local.env`.

die() {
	echo "$*" >&2
	exit 1
}

# --- Target validation ----------------------------------------------------

validate_target() {
	local target="$1"
	local usage="$2"

	[[ -n "$target" ]] || die "$usage"
	[[ "$target" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] ||
		die "invalid target '$target'; use letters, numbers, '_' or '-', starting with a letter"
}

target_is_configured() {
	local target="$1"
	local known

	declare -p TARGETS >/dev/null 2>&1 ||
		die "missing TARGETS array in lab.local.env"

	for known in "${TARGETS[@]}"; do
		[[ "$known" == "$target" ]] && return 0
	done

	die "unknown target '$target'; add it to TARGETS in lab.local.env"
}

target_cfg() {
	local target="$1"
	local key="$2"
	local map_name="TARGET_${key}"

	declare -p "$map_name" >/dev/null 2>&1 || return 0
	local -n map="$map_name"
	printf '%s' "${map[$target]:-}"
}

target_require_cfg() {
	local target="$1"
	local key="$2"
	local value

	value="$(target_cfg "$target" "$key")"
	[[ -n "$value" ]] || die "missing TARGET_${key}[$target] in lab.local.env"
	printf '%s' "$value"
}

require_debian_host() {
	command -v apt-get >/dev/null 2>&1 ||
		die "missing apt-get; the development host must be Debian-based (Debian, Ubuntu, WSL Ubuntu, ...)"
}

# --- Lab env loading ------------------------------------------------------

# Validate that lab.local.env exists under repo_root and return its path on
# stdout. Caller is expected to `source` the returned path directly so the
# `declare -A TARGET_*=...` entries land in the script's global scope (a
# function-internal source would scope them to the function).
lab_env_file() {
	local repo_root="$1"
	local env_file="$repo_root/lab.local.env"
	[[ -f "$env_file" ]] || die "missing $env_file; copy lab.example.env to lab.local.env and edit it for your machines"
	printf '%s' "$env_file"
}

# --- Per-target connection setup ------------------------------------------

# Read TARGET_* config for the given target and populate LAB_* globals used
# by every remote helper below. Validates that ssh password tooling is
# available if a password is configured.
#
# After this returns, the following globals are set:
#   LAB_TARGET              target name
#   LAB_SSH_HOST/PORT/USER  raw connection details
#   LAB_SSH_PASS            ssh password ("" when using keys)
#   LAB_SUDO_PASS_B64       base64-encoded sudo password (for piping into sudo -S)
#   LAB_REMOTE_DIR          target staging dir (with default)
#   LAB_SSH_TARGET          "user@host" form for use in commands
#   LAB_SSH_CMD             array, ready to invoke (includes sshpass wrapping)
#   LAB_SCP_CMD             array, ready to invoke (includes sshpass wrapping)
#   LAB_RSYNC_RSH           rsync -e value (includes sshpass wrapping)
lab_load_target() {
	local target="$1"
	target_is_configured "$target"

	# shellcheck disable=SC2034  # LAB_TARGET is consumed by sourcing scripts.
	LAB_TARGET="$target"
	LAB_SSH_HOST="$(target_require_cfg "$target" SSH_HOST)"
	LAB_SSH_PORT="$(target_cfg "$target" SSH_PORT)"
	LAB_SSH_USER="$(target_require_cfg "$target" SSH_USER)"
	LAB_SSH_PASS="$(target_cfg "$target" SSH_PASS)"
	LAB_REMOTE_DIR="$(target_cfg "$target" REMOTE_DIR)"

	local sudo_pass
	sudo_pass="$(target_cfg "$target" SUDO_PASS)"

	LAB_SSH_PORT="${LAB_SSH_PORT:-22}"
	sudo_pass="${sudo_pass:-$LAB_SSH_PASS}"
	LAB_SUDO_PASS_B64="$(printf '%s' "$sudo_pass" | base64 -w0)"
	LAB_REMOTE_DIR="${LAB_REMOTE_DIR:-/tmp/kmod-debug-lab}"

	local ssh_bin scp_bin sshpass_bin
	ssh_bin="${SSH_BIN:-ssh}"
	scp_bin="${SCP_BIN:-scp}"
	sshpass_bin="${SSHPASS_BIN:-sshpass}"

	if [[ -n "$LAB_SSH_PASS" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
		die "TARGET_SSH_PASS[$target] is set but '$sshpass_bin' is not installed; install it with: sudo apt-get install -y sshpass"
	fi

	LAB_SSH_TARGET="$LAB_SSH_USER@$LAB_SSH_HOST"

	# LAB_SSH_CMD and LAB_SCP_CMD are flag-only — they do NOT include the
	# target. Helpers (lab_ssh, lab_scp_to) and direct callers append the
	# target themselves. This matters because ssh treats anything after the
	# host as the remote command, so flags like `-t` must be inserted before
	# the target.
	LAB_SSH_CMD=("$ssh_bin" -o StrictHostKeyChecking=accept-new -p "$LAB_SSH_PORT")
	LAB_SCP_CMD=("$scp_bin" -o StrictHostKeyChecking=accept-new -P "$LAB_SSH_PORT")
	LAB_RSYNC_RSH="$ssh_bin -o StrictHostKeyChecking=accept-new -p $LAB_SSH_PORT"
	if [[ -n "$LAB_SSH_PASS" ]]; then
		LAB_SSH_CMD=("$sshpass_bin" -e "${LAB_SSH_CMD[@]}")
		LAB_SCP_CMD=("$sshpass_bin" -e "${LAB_SCP_CMD[@]}")
		LAB_RSYNC_RSH="$sshpass_bin -e $LAB_RSYNC_RSH"
	fi
}

# --- Remote command helpers -----------------------------------------------
#
# All of these require a prior `lab_load_target` call.

# Emit a shell prefix that pipes the cached sudo password into `sudo -S`. Used
# inside remote command strings, e.g.
#   lab_ssh "$(lab_remote_sudo_prefix)cat /usr/lib/debug/boot/vmlinux-*"
# When no password was configured, the prefix is plain `sudo `.
lab_remote_sudo_prefix() {
	if [[ -n "$LAB_SUDO_PASS_B64" ]]; then
		printf "printf '%%s\\n' \"\$(printf '%%s' '%s' | base64 -d)\" | sudo -S " "$LAB_SUDO_PASS_B64"
	else
		printf "sudo "
	fi
}

# Run a command on the target. Arguments after the function name are passed
# through to ssh as the remote command (typically one quoted shell string).
lab_ssh() {
	SSHPASS="$LAB_SSH_PASS" "${LAB_SSH_CMD[@]}" "$LAB_SSH_TARGET" "$@"
}

# Run a command on the target with the sudo prefix prepended. Arguments are
# concatenated into a single shell string after the prefix.
lab_ssh_sudo() {
	lab_ssh "$(lab_remote_sudo_prefix)$*"
}

# Copy a local file to the target. The remote path is absolute.
lab_scp_to() {
	local local_path="$1"
	local remote_path="$2"
	SSHPASS="$LAB_SSH_PASS" "${LAB_SCP_CMD[@]}" "$local_path" "$LAB_SSH_TARGET:$remote_path"
}

# Rsync a remote path (file or dir) into a local destination. Extra rsync
# args can be appended.
lab_rsync_from() {
	local remote_src="$1"
	local local_dst="$2"
	shift 2
	SSHPASS="$LAB_SSH_PASS" "${RSYNC_BIN:-rsync}" -a -e "$LAB_RSYNC_RSH" "$@" \
		"$LAB_SSH_TARGET:$remote_src" "$local_dst"
}
