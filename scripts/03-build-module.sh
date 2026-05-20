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
cache_dir="$repo_root/.kernel-cache/$target"
kernel_file="$cache_dir/kernel.release"
kdir="$cache_dir/build"

if [[ ! -f "$kernel_file" || ! -d "$kdir" ]]; then
	echo "missing kernel cache for $target" >&2
	echo "run scripts/02-setup-wsl-build.sh $target first" >&2
	exit 1
fi

kernel="$(<"$kernel_file")"
intermediate_dir="$repo_root/build/intermediate/$target/$kernel"
artifact_dir="$repo_root/build/artifacts/$target/$kernel"

echo "building hello.ko for $target kernel $kernel"
make -C "$repo_root" \
	KDIR="$kdir" \
	BUILD_ID="$target/$kernel" \
	INTERMEDIATE_DIR="$intermediate_dir" \
	ARTIFACT_DIR="$artifact_dir" \
	clean modules

echo "built $artifact_dir/hello.ko"
