#!/usr/bin/env bash
set -euo pipefail
# Run inside the completed diagnostic image, with no host mounts or devices.
k=7.2.11-300.fc45.x86_64
rpm -q kernel-core xorg-x11-drv-nvidia
[[ $(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}' kernel-core) == "$k" ]]
[[ $(rpm -q --qf '%{VERSION}' xorg-x11-drv-nvidia) == 615.71.09 ]]
bootc container lint
(cd "/usr/lib/modules/$k/extra/nvidia" && sha256sum -c /usr/share/nvidia/sem-diag/SIGNED-MODULES.sha256)
# The kernel module XZ decoder rejects CRC64 even though user-space xz accepts it.
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    check=$(xz --robot --list "/usr/lib/modules/$k/extra/nvidia/$module.ko.xz" | awk '$1 == "file" {print $7}')
    [[ $check == CRC32 ]]
done
modinfo -k "$k" -F parm nvidia-drm | grep '^sem_diag:'
grep -qx 'options nvidia_drm sem_diag=1' /usr/lib/modprobe.d/nvidia-sem-diag.conf
grep -Fq 'nvidia_drm.sem_diag=1' /usr/lib/bootc/kargs.d/02-nvidia-sem-diag.toml
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
lsinitrd --unpack "/usr/lib/modules/$k/initramfs.img" >/dev/null
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    image_path=$(modinfo -k "$k" -F filename "$module")
    init_path=$(find . -type f -name "$module.ko.xz")
    test -n "$init_path"
    cmp "$image_path" "$init_path"
    [[ $(modinfo -F version "$init_path") == 615.71.09 ]]
    test -n "$(modinfo -F signer "$init_path")"
done
config=$(find . -type f -name nvidia-sem-diag.conf)
grep -qx 'options nvidia_drm sem_diag=1' "$config"
for module in nvidia-drm nvidia-modeset; do
    xz -dc "/usr/lib/modules/$k/extra/nvidia/$module.ko.xz" > "$work/$module.ko"
    grep -aFq '615.71.09-sem-diag-v1' "$work/$module.ko"
done
test ! -e /run/secrets/nvidia_mok_key
test ! -e /etc/pki/akmods/private/private_key.priv
printf 'Image, signed modules, private KAPI handshake and initramfs verified.\n'
