#!/usr/bin/env bash
set -euo pipefail
base=$(cd -- "$(dirname -- "$0")" && pwd)
source_dir="$base/work/source"
commit=61dcc93722ecb418bb5f2e00923f05b4b8051dd1
kernel=${KERNEL_UNAME:-$(uname -r)}
mkdir -p "$base/work"
if [[ ! -d $source_dir ]]; then
    git clone --depth 1 --branch 615.71.09 https://github.com/NVIDIA/open-gpu-kernel-modules.git "$source_dir"
fi
[[ $(git -C "$source_dir" rev-parse HEAD) == "$commit" ]] || { echo 'Unexpected source revision'; exit 1; }
if git -C "$source_dir" diff --quiet; then
    git -C "$source_dir" apply --check "$base/0001-display-semaphore-diagnostics.patch"
    git -C "$source_dir" apply "$base/0001-display-semaphore-diagnostics.patch"
else
    git -C "$source_dir" diff > "$base/work/current.patch"
    cmp "$base/work/current.patch" "$base/0001-display-semaphore-diagnostics.patch" || {
        echo 'Source changes differ from the diagnostic patch; refusing to overwrite them'; exit 1;
    }
fi
git -C "$source_dir" diff --cached --quiet || { echo 'Source has staged changes'; exit 1; }
test -f "/lib/modules/$kernel/build/Makefile"
git -C "$source_dir" diff --check
cmp "$source_dir/kernel-open/common/inc/nvkms-kapi.h" "$source_dir/src/nvidia-modeset/kapi/interface/nvkms-kapi.h"
nice -n 10 make -C "$source_dir" -j"${BUILD_JOBS:-4}" modules KERNEL_UNAME="$kernel" 2>&1 | tee "$base/work/build.log"
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    path="$source_dir/kernel-open/$module.ko"
    test "$(modinfo -F version "$path")" = 615.71.09
    [[ $(modinfo -F vermagic "$path") == "$kernel "* ]]
    sha256sum "$path"
done | tee "$base/work/modules.sha256"
modinfo -F parm "$source_dir/kernel-open/nvidia-drm.ko" | grep '^sem_diag:'
sha256sum "$base/0001-display-semaphore-diagnostics.patch" > "$base/work/patch.sha256"
printf 'Build validated for %s. No modules installed.\n' "$kernel"
