#!/usr/bin/env bash
# scripts/lib/common.sh — shared helpers sourced by every numbered script.
#
# Naming:
#   die, validate_target, target_*    bare functions; no global state required.
#   lab_*                             higher-level helpers; rely on globals
#                                     populated by `lab_load_target`.
#   LAB_*                             globals populated by `lab_load_target`.
#                                     Scripts should call lab_ssh / lab_ssh_sudo
#                                     / lab_scp_to / lab_rsync_from rather than
#                                     touching the underlying ssh/scp/sshpass
#                                     binaries directly.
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
#   LAB_SUDO_PASS           sudo password ("" when sudo is passwordless / NOPASSWD)
#   LAB_REMOTE_DIR          target staging dir (with per-user default)
#   LAB_SSH_TARGET          "user@host" form for use in commands
#   LAB_SSH_CMD             array, ready to invoke (includes sshpass + timeouts)
#   LAB_SCP_CMD             array, ready to invoke (includes sshpass + timeouts)
#   LAB_RSYNC_RSH           rsync -e value (includes sshpass + timeouts)
lab_load_target() {
	local target="$1"
	target_is_configured "$target"

	# shellcheck disable=SC2034  # LAB_TARGET is consumed by sourcing scripts.
	LAB_TARGET="$target"
	LAB_SSH_HOST="$(target_require_cfg "$target" SSH_HOST)"
	LAB_SSH_PORT="$(target_cfg "$target" SSH_PORT)"
	LAB_SSH_USER="$(target_require_cfg "$target" SSH_USER)"
	LAB_SSH_PASS="$(target_cfg "$target" SSH_PASS)"
	LAB_SUDO_PASS="$(target_cfg "$target" SUDO_PASS)"
	LAB_REMOTE_DIR="$(target_cfg "$target" REMOTE_DIR)"

	LAB_SSH_PORT="${LAB_SSH_PORT:-22}"
	# Sudo password falls back to ssh password — common single-user dev case.
	LAB_SUDO_PASS="${LAB_SUDO_PASS:-$LAB_SSH_PASS}"
	# Per-user default so two devs on the same host don't collide on /tmp.
	LAB_REMOTE_DIR="${LAB_REMOTE_DIR:-/tmp/kmod-debug-lab-$LAB_SSH_USER}"

	local ssh_bin scp_bin sshpass_bin
	ssh_bin="${SSH_BIN:-ssh}"
	scp_bin="${SCP_BIN:-scp}"
	sshpass_bin="${SSHPASS_BIN:-sshpass}"

	if [[ -n "$LAB_SSH_PASS" ]] && ! command -v "$sshpass_bin" >/dev/null 2>&1; then
		die "TARGET_SSH_PASS[$target] is set but '$sshpass_bin' is not installed; install it with: sudo apt-get install -y sshpass"
	fi

	LAB_SSH_TARGET="$LAB_SSH_USER@$LAB_SSH_HOST"

	# LAB_SSH_CMD and LAB_SCP_CMD are flag-only — they do NOT include the
	# target. Helpers and direct callers append the target themselves so
	# `ssh ... -t user@host cmd` works (anything after the host is treated
	# as the remote command by ssh).
	#
	# ConnectTimeout fails fast (10s) if the target is unreachable instead
	# of blocking for minutes. ServerAliveInterval keeps long-lived
	# connections (e.g. the 30s symbol-discovery loop) from being dropped
	# by NAT idle timers.
	local ssh_opts=(
		-o StrictHostKeyChecking=accept-new
		-o ConnectTimeout=10
		-o ServerAliveInterval=15
	)
	LAB_SSH_CMD=("$ssh_bin" "${ssh_opts[@]}" -p "$LAB_SSH_PORT")
	LAB_SCP_CMD=("$scp_bin" "${ssh_opts[@]}" -P "$LAB_SSH_PORT")
	LAB_RSYNC_RSH="$ssh_bin ${ssh_opts[*]} -p $LAB_SSH_PORT"
	if [[ -n "$LAB_SSH_PASS" ]]; then
		LAB_SSH_CMD=("$sshpass_bin" -e "${LAB_SSH_CMD[@]}")
		LAB_SCP_CMD=("$sshpass_bin" -e "${LAB_SCP_CMD[@]}")
		LAB_RSYNC_RSH="$sshpass_bin -e $LAB_RSYNC_RSH"
	fi
}

# --- Remote command helpers -----------------------------------------------
#
# All of these require a prior `lab_load_target` call.

# Run a command on the target. Arguments are passed through to ssh as the
# remote command (typically one quoted shell string). Inherits stdin from
# the caller — handy when callers want to pipe data in (e.g. lab_ssh_sudo
# pipes the sudo password).
lab_ssh() {
	SSHPASS="$LAB_SSH_PASS" "${LAB_SSH_CMD[@]}" "$LAB_SSH_TARGET" "$@"
}

# Run a command on the target as root. The sudo password reaches the remote
# `sudo -S` via ssh's stdin, which means it never appears in any process's
# argv on the target — `ps auxww` is clean. When LAB_SUDO_PASS is empty
# (NOPASSWD sudo or sudo configured for passwordless), the empty string is
# piped and sudo proceeds without prompting.
#
# Why `-k`: without it, if sudo has cached credentials from an earlier
# invocation (e.g. `scripts/00-check-target.sh` just ran, or the user did
# `sudo` on the target within the last 5 min), `sudo -S` skips the stdin
# read entirely. The piped password then leaks into whatever inherits
# stdin from sudo — for `sudo bash -s`, the password line becomes bash's
# first script line and you get `bash: line 1: a: command not found`.
# `-k` ignores the cache for THIS invocation only; it does NOT invalidate
# the user's existing sudo timestamp.
#
# Callers that need to feed their own stdin to the remote command (e.g.
# rsync) should use `lab_rsync_from` / scp helpers instead — those take a
# different path that doesn't compete for stdin.
lab_ssh_sudo() {
	printf '%s\n' "$LAB_SUDO_PASS" |
		SSHPASS="$LAB_SSH_PASS" "${LAB_SSH_CMD[@]}" "$LAB_SSH_TARGET" "sudo -k -S -p '' $*"
}

# Copy a local file to the target. The remote path is absolute.
lab_scp_to() {
	local local_path="$1"
	local remote_path="$2"
	SSHPASS="$LAB_SSH_PASS" "${LAB_SCP_CMD[@]}" "$local_path" "$LAB_SSH_TARGET:$remote_path"
}

# Rsync a remote path (file or dir) into a local destination. Extra rsync
# args can be appended — notably `--rsync-path='sudo rsync'` for paths only
# root can read (vmlinux), and `--delete` for tree mirroring.
lab_rsync_from() {
	local remote_src="$1"
	local local_dst="$2"
	shift 2
	SSHPASS="$LAB_SSH_PASS" "${RSYNC_BIN:-rsync}" -a -e "$LAB_RSYNC_RSH" "$@" \
		"$LAB_SSH_TARGET:$remote_src" "$local_dst"
}

# --- Preflight ------------------------------------------------------------

# Fast, non-mutating connection check. Verifies SSH reachable, and (by
# default) that sudo works. Pass `--no-sudo` to skip the sudo test — useful
# in `scripts/01-provision-target.sh`, which a fresh user might be running
# *to* configure sudo for the first time.
#
# Called at the top of 01/02/04 so failures surface before any real work.
# `scripts/00-check-target.sh` runs a longer-form report on top of this.
# shellcheck disable=SC2120  # arg is optional (--no-sudo); callers without it are intentional.
lab_check_connection() {
	local check_sudo=1
	[[ "${1:-}" == "--no-sudo" ]] && check_sudo=0

	if ! lab_ssh 'true' 2>/dev/null; then
		die "cannot reach $LAB_SSH_TARGET over ssh (port $LAB_SSH_PORT).
- check TARGET_SSH_HOST/PORT/USER for '$LAB_TARGET' in lab.local.env
- if the VM is up, try by hand: ssh -p $LAB_SSH_PORT $LAB_SSH_TARGET
- if you're using passwords, confirm TARGET_SSH_PASS[$LAB_TARGET] is set"
	fi
	if (( check_sudo )) && ! lab_ssh_sudo 'true' 2>/dev/null; then
		die "ssh reaches $LAB_SSH_TARGET but sudo doesn't work there.
- check TARGET_SUDO_PASS[$LAB_TARGET] in lab.local.env (defaults to TARGET_SSH_PASS)
- on the target, confirm: sudo -n -v  (or run sudo by hand once to cache creds)
- consider configuring NOPASSWD for the lab user on long-lived dev targets"
	fi
}
