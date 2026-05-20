#!/usr/bin/env bash

die() {
	echo "$*" >&2
	exit 1
}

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
		die "missing apt-get; the development host must be Debian-based"
}
