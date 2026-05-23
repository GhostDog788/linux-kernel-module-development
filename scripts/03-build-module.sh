#!/usr/bin/env bash
set -euo pipefail

target="${1:-}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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

module_dir="$repo_root/module"
if [[ ! -e "$module_dir/Makefile" && ! -e "$module_dir/Kbuild" ]]; then
	echo "no Makefile or Kbuild under $module_dir" >&2
	echo "drop your module project under module/ (see module/README.md)" >&2
	exit 1
fi

kernel="$(<"$kernel_file")"
intermediate_dir="$repo_root/build/intermediate/$target/$kernel"
artifact_dir="$repo_root/build/artifacts/$target/$kernel"

echo "building module under $module_dir for $target kernel $kernel"
make -C "$repo_root" \
	KDIR="$kdir" \
	BUILD_ID="$target/$kernel" \
	INTERMEDIATE_DIR="$intermediate_dir" \
	ARTIFACT_DIR="$artifact_dir" \
	MODULE_DIR="$module_dir" \
	clean modules

mapfile -t kos < <(find "$artifact_dir" -maxdepth 1 -name '*.ko' -type f | sort)
if [[ ${#kos[@]} -eq 0 ]]; then
	echo "build produced no .ko under $artifact_dir" >&2
	exit 1
fi
for ko in "${kos[@]}"; do
	echo "built $ko"
done
