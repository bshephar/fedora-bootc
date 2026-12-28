#!/usr/bin/bash
# Host-side wrapper. Builds locally only: never pushes, stages, or reboots.
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "Usage: $0 COMPLETED_RPM_REPO MOK_PRIVATE_KEY MOK_DER_CERT" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
repo=$(sudo -n realpath "$1")
key=$(sudo -n realpath "$2")
cert=$(sudo -n realpath "$3")
tag=${TEST_IMAGE:-ghcr.io/bshephar/fedora-bootc:45-linux-next-$(date +%Y%m%d)}
[[ $tag == *:45-linux-next-* ]] || { echo 'Refusing non-test image tag' >&2; exit 1; }
sudo -n test -f "$repo/repodata/repomd.xml"
sudo -n test -f "$repo/open-gpu-kernel-modules.tar.gz"
# mokutil exits non-zero for a present key. On the previous deployment it said
# "already enrolled"; once that image's embedded cert is in the firmware
# trusted keyring the same cert is reported as already trusted instead.
enrollment=$(sudo -n mokutil --test-key "$cert" 2>&1 || true)
[[ $enrollment == *'is already enrolled' || $enrollment == *'is already in the built-in trusted keyring' ]] || {
    printf '%s\n' "$enrollment" >&2
    exit 1
}
sudo -n bash -c 'cd "$1" && sha512sum -c SHA512SUMS' -- "$(dirname "$repo")"
context=$(sudo -n mktemp -d /var/tmp/nvidia-next-rpms.XXXXXX)
trap 'sudo -n rm -rf "$context"' EXIT
sudo -n cp -a "$repo/." "$context/"
sudo -n chcon -R -t container_file_t -l s0 "$context"
version=$(sudo -n python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$context/open-kernel-build.json")
commit=$(sudo -n python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["open_kernel_modules"]["commit"])' "$context/open-kernel-build.json")
patch_sha=$(sha256sum "$root/nvidia-linux-next-compat.patch" | cut -d' ' -f1)
stamp=$(date +%Y%m%dT%H%M%S)
logdir=$root/nvidia-rpms/work
sudo -n podman build --target linux-next \
    --build-context "nvidia_rpms=$context" \
    --build-context kernel_modules="$root/linux-next/empty-context" \
    --build-context kernel_headers="$root/linux-next/empty-context" \
    --build-arg "NVIDIA_VERSION=$version" \
    --build-arg "NVIDIA_OPEN_COMMIT=$commit" \
    --build-arg "NVIDIA_LINUX_NEXT_PATCH_SHA256=$patch_sha" \
    --build-arg "KERNEL_BUILD_JOBS=${KERNEL_BUILD_JOBS:-8}" \
    --secret "id=nvidia_mok_key,src=$key" \
    --secret "id=nvidia_mok_cert,src=$cert" \
    --iidfile "$logdir/linux-next-$stamp.id" \
    -t "$tag" -f "$root/Containerfile" "$root" \
    2>&1 | tee "$logdir/linux-next-build-$stamp.log"
sudo -n podman run --rm --network=none "$tag" bootc container lint \
    2>&1 | tee "$logdir/linux-next-lint-$stamp.log"
sudo -n podman run --rm --network=none --entrypoint bash "$tag" -euo pipefail -c '
    cat /usr/share/linux-next/build.json
    kver=$(python3 -c '\''import json; print(json.load(open("/usr/share/linux-next/build.json"))["kernel_release"])'\'')
    sbverify --cert /usr/share/linux-next/signing-cert.pem "/usr/lib/modules/$kver/vmlinuz"
    test "$(find /usr/lib/modules -name vmlinuz -type f | wc -l)" -eq 1
    for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
        modinfo -k "$kver" "$module" | grep -E "^(filename|version|license|vermagic|signer|sig_key):"
    done
    test -z "$(find /etc/pki/akmods/private -type f -print -quit)"
    test -f "/usr/lib/modules/$kver/initramfs.img"
' 2>&1 | tee "$logdir/linux-next-verification-$stamp.log"
printf 'Local test image ready: %s\nNot pushed or staged. See linux-next/README.md for operator deployment.\n' "$tag"
