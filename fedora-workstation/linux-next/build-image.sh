#!/usr/bin/bash
# Build a Fedora 45 bootc image without recompiling a kernel that already exists.
#
#   build-image.sh [--print-plan] [--nvidia-version VERSION] \
#       [--kernel-version RELEASE] [--rpm-repo DIR] \
#       [--mok-key FILE] [--mok-cert FILE]
#
# --nvidia-version defaults to the newest completed local RPM repository.
# --kernel-version defaults to empty: use the kernel already in the updated
# Fedora container. A custom release is reused only when $KERNEL_CACHE already
# contains its modules and headers. A missing custom kernel is not compiled
# implicitly; the script explains how to record it and stops.
# --print-plan pulls the base image, prints resolved inputs, and does not build.
#
# Builds locally only. Never pushes, stages, or reboots.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
print_plan=0
nvidia_version=
kernel_version=
rpm_repo=
mok_key=${NVIDIA_MOK_KEY:-}
mok_cert=${NVIDIA_MOK_CERT:-}
cache=${KERNEL_CACHE:-$HOME/linux-next-kernels}
base_image=${FEDORA_BASE_IMAGE:-quay.io/fedora-ostree-desktops/silverblue:45}

usage() {
    sed -n '2,15p' "$0" >&2
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --print-plan) print_plan=1; shift ;;
        --nvidia-version) nvidia_version=${2:?}; shift 2 ;;
        --kernel-version) kernel_version=${2:?}; shift 2 ;;
        --rpm-repo) rpm_repo=${2:?}; shift 2 ;;
        --mok-key) mok_key=${2:?}; shift 2 ;;
        --mok-cert) mok_cert=${2:?}; shift 2 ;;
        -h|--help) usage ;;
        *) echo "Unknown argument: $1" >&2; usage ;;
    esac
done

# One enrolled pair on this machine is enough. Do not hardcode its filename.
if [[ -z $mok_key ]]; then
    mapfile -t _mok_keys < <(sudo -n find /etc/pki/akmods/private -maxdepth 1 -type f -name '*.priv' | sort)
    [[ ${#_mok_keys[@]} -eq 1 ]] || {
        echo "Pass --mok-key or set NVIDIA_MOK_KEY; found ${#_mok_keys[@]} private keys" >&2
        exit 1
    }
    mok_key=${_mok_keys[0]}
fi
if [[ -z $mok_cert ]]; then
    mapfile -t _mok_certs < <(sudo -n find /etc/pki/akmods/certs -maxdepth 1 -type f -name '*.der' | sort)
    [[ ${#_mok_certs[@]} -eq 1 ]] || {
        echo "Pass --mok-cert or set NVIDIA_MOK_CERT; found ${#_mok_certs[@]} certificates" >&2
        exit 1
    }
    mok_cert=${_mok_certs[0]}
fi

[[ $nvidia_version =~ ^$|^[0-9]+(\.[0-9]+){2}$ ]] || {
    echo "Invalid NVIDIA version: $nvidia_version" >&2; exit 2
}
[[ $kernel_version =~ ^$|^[0-9A-Za-z._+-]+$ ]] || {
    echo "Invalid kernel version: $kernel_version" >&2; exit 2
}

if [[ -z $rpm_repo ]]; then
    rpm_repo=$(sudo -n python3 - "$root/nvidia-rpms/work" <<'PY'
import json, pathlib, sys
found = []
for manifest in pathlib.Path(sys.argv[1]).glob("git-*/results/*/repo/open-kernel-build.json"):
    repo = manifest.parent
    if (repo / "repodata/repomd.xml").is_file() and (repo / "open-gpu-kernel-modules.tar.gz").is_file():
        data = json.loads(manifest.read_text())
        found.append((tuple(int(part) for part in data["version"].split(".")), str(repo)))
if not found:
    raise SystemExit("no completed NVIDIA RPM repository")
print(sorted(found)[-1][1])
PY
    )
fi
rpm_repo=$(sudo -n realpath "$rpm_repo")
mok_key=$(sudo -n realpath "$mok_key")
mok_cert=$(sudo -n realpath "$mok_cert")
repo_version=$(sudo -n python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$rpm_repo/open-kernel-build.json")
if [[ -z $nvidia_version ]]; then
    nvidia_version=$repo_version
fi
[[ $nvidia_version == "$repo_version" ]] || {
    echo "RPM repo is $repo_version, not requested $nvidia_version" >&2
    exit 1
}

enrollment=$(sudo -n mokutil --test-key "$mok_cert" 2>&1 || true)
[[ $enrollment == *'is already enrolled' || $enrollment == *'is already in the built-in trusted keyring' ]] || {
    printf '%s\n' "$enrollment" >&2
    exit 1
}

echo "Pulling $base_image"
sudo -n podman pull "$base_image" >/dev/null
container_kernel=$(sudo -n podman run --rm --network=none "$base_image" \
    rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core)
[[ $(wc -l <<<"$container_kernel") == 1 && -n $container_kernel ]]
base_version=$(sudo -n podman image inspect "$base_image" \
    --format '{{index .Config.Labels "org.opencontainers.image.version"}}')
echo "Fedora base $base_version contains kernel $container_kernel"

target=workstation
reuse=
headers=
empty=$(mktemp -d)
trap 'rm -rf "$empty"' EXIT
kernel_context=$empty
header_context=$empty
if [[ -z $kernel_version || $kernel_version == "$container_kernel" ]]; then
    kernel_version=$container_kernel
    echo "Using container kernel $kernel_version; no custom kernel compile."
else
    candidate=
    for dir in "$cache/$kernel_version" "/usr/lib/modules/$kernel_version"; do
        if sudo -n test -f "$dir/vmlinuz" && sudo -n test -f "$dir/manifest.json"; then
            candidate=$dir
            break
        fi
    done
    headers=${candidate:+$cache/$kernel_version/headers}
    if [[ -z $candidate || ! -f ${headers:-/missing}/Makefile ]]; then
        printf 'Kernel %s is not in the Fedora container and has no recorded tree in %s.\n' \
            "$kernel_version" "$cache" >&2
        printf 'Refusing to start an implicit kernel compile. Record modules/ and headers/ there first.\n' >&2
        printf 'The booted deployment can seed the cache when it is the requested release:\n' >&2
        printf '  sudo install -d %q\n' "$cache/$kernel_version" >&2
        printf '  sudo cp -a /usr/lib/modules/%q/. %q/modules/\n' \
            "$kernel_version" "$cache/$kernel_version" >&2
        printf 'headers/ must be the source tree that produced that exact release.\n' >&2
        rm -rf "$empty"
        exit 1
    fi
    target=linux-next
    reuse=$kernel_version
    kernel_context=$candidate
    header_context=$headers
    echo "Reusing compiled kernel $candidate"
fi

stamp=$(date +%Y%m%d)
tag=${TEST_IMAGE:-ghcr.io/bshephar/fedora-bootc:45-${stamp}}
if [[ $target == linux-next ]]; then
    tag=${TEST_IMAGE:-ghcr.io/bshephar/fedora-bootc:45-linux-next-${stamp}}
fi
[[ $tag == ghcr.io/bshephar/fedora-bootc:45* ]] || {
    echo "Refusing tag outside ghcr.io/bshephar/fedora-bootc:45*: $tag" >&2
    exit 1
}
if [[ $print_plan == 1 ]]; then
    commit=$(sudo -n python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["open_kernel_modules"]["commit"])' "$rpm_repo/open-kernel-build.json")
    base_digest=$(sudo -n podman image inspect "$base_image" --format '{{.Digest}}')
    printf 'base_image=%s\nbase_version=%s\nbase_digest=%s\nkernel=%s\ntarget=%s\nnvidia_version=%s\nnvidia_commit=%s\nrpm_repo=%s\nmok_key=%s\nmok_cert=%s\ntag=%s\n' \
        "$base_image" "$base_version" "$base_digest" "$kernel_version" "$target" \
        "$nvidia_version" "$commit" "$rpm_repo" "$mok_key" "$mok_cert" "$tag"
    exit 0
fi

logdir=$root/nvidia-rpms/work
mkdir -p "$logdir"
exec 9>"$logdir/.image-build.lock"
flock -n 9 || {
    echo "Refusing to build: another image build holds $logdir/.image-build.lock" >&2
    exit 1
}
context=$(sudo -n mktemp -d /var/tmp/nvidia-image-rpms.XXXXXX)
trap 'sudo -n rm -rf "$context"; rm -rf "$empty"' EXIT
sudo -n cp -a "$rpm_repo/." "$context/"
sudo -n chcon -R -t container_file_t -l s0 "$context"
commit=$(sudo -n python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["open_kernel_modules"]["commit"])' "$context/open-kernel-build.json")
build_args=(
    --target "$target"
    --build-context "nvidia_rpms=$context"
    --build-context "kernel_modules=$kernel_context"
    --build-context "kernel_headers=$header_context"
    --build-arg "NVIDIA_VERSION=$nvidia_version"
    --build-arg "NVIDIA_OPEN_COMMIT=$commit"
    --secret "id=nvidia_mok_key,src=$mok_key"
    --secret "id=nvidia_mok_cert,src=$mok_cert"
)
if [[ -n $reuse ]]; then
    patch_sha=$(sha256sum "$root/nvidia-linux-next-compat.patch" | cut -d' ' -f1)
    build_args+=(
        --build-arg "NVIDIA_LINUX_NEXT_PATCH_SHA256=$patch_sha"
        --build-arg "REUSE_KERNEL_RELEASE=$reuse"
        --build-arg "KERNEL_BUILD_JOBS=${KERNEL_BUILD_JOBS:-8}"
    )
fi
sudo -n podman build "${build_args[@]}" -t "$tag" -f "$root/Containerfile" "$root" \
    2>&1 | tee "$logdir/image-build-$stamp.log"
sudo -n podman run --rm --network=none "$tag" bootc container lint \
    2>&1 | tee "$logdir/image-lint-$stamp.log"
printf 'Local image ready: %s\nKernel: %s\nNVIDIA: %s\nNot pushed or staged.\n' \
    "$tag" "$kernel_version" "$nvidia_version"
