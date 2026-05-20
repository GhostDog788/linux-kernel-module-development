#!/usr/bin/env bash
set -euo pipefail

target="${1:-}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$repo_root/scripts/lib/common.sh"
validate_target "$target" "usage: $0 <target>"

cache_dir="$repo_root/.kernel-cache/$target"
kernel_file="$cache_dir/kernel.release"
kdir="$cache_dir/build"

if [[ ! -f "$kernel_file" || ! -d "$kdir" ]]; then
	echo "missing kernel cache for $target" >&2
	echo "run scripts/02-setup-host-build.sh $target first" >&2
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
