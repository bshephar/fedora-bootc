#!/usr/bin/env bash
set -euo pipefail
k=7.2.11-300.fc45.x86_64
version=615.71.09
input=/run/nvidia-diag
key=/run/secrets/nvidia_mok_key
cert=/run/secrets/nvidia_mok_cert
[[ $(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}' kernel-core) == "$k" ]]
[[ $(rpm -q --qf '%{VERSION}' xorg-x11-drv-nvidia) == "$version" ]]
cd "$input"
sha256sum --check SHA256SUMS
key_pub=$(openssl pkey -in "$key" -pubout -outform DER | sha256sum | cut -d' ' -f1)
cert_pub=$(openssl x509 -inform DER -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)
[[ $key_pub == "$cert_pub" ]]
signer=$(openssl x509 -inform DER -in "$cert" -noout -subject -nameopt RFC2253 | sed -n 's/^subject=CN=\([^,]*\).*$/\1/p')
sig_key=$(openssl x509 -inform DER -in "$cert" -noout -serial | cut -d= -f2 | sed 's/../&:/g; s/:$//' | tr '[:lower:]' '[:upper:]')
test -n "$signer"
work=$(mktemp -d)
created_roothome=0
cleanup() {
    rm -rf "$work"
    if (( created_roothome )); then rmdir /var/roothome; fi
}
trap cleanup EXIT
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    original=$(modinfo -k "$k" -F filename "$module")
    [[ $original == /lib/modules/"$k"/extra/nvidia/"$module".ko.xz || $original == /usr/lib/modules/"$k"/extra/nvidia/"$module".ko.xz ]]
    [[ $(modinfo -F version "$input/$module.ko") == "$version" ]]
    [[ $(modinfo -F vermagic "$input/$module.ko") == "$k "* ]]
    cp "$input/$module.ko" "$work/$module.ko"
    "/usr/lib/modules/$k/build/scripts/sign-file" sha256 "$key" "$cert" "$work/$module.ko"
    [[ $(modinfo -F signer "$work/$module.ko") == "$signer" ]]
    [[ $(modinfo -F sig_key "$work/$module.ko" | tr '[:lower:]' '[:upper:]') == "$sig_key" ]]
    xz --check=crc32 --threads=1 --lzma2=dict=1MiB -c "$work/$module.ko" > "$original"
done
modinfo -k "$k" -F parm nvidia-drm | grep '^sem_diag:'
[[ $(modinfo -k "$k" -F license nvidia) == 'Dual MIT/GPL' ]]
install -d /usr/share/nvidia/sem-diag /usr/lib/bootc/kargs.d
install -m0644 "$input/VALIDATION.json" "$input/SHA256SUMS" "$input/0001-display-semaphore-diagnostics.patch" /usr/share/nvidia/sem-diag/
(cd /usr/lib/modules/"$k"/extra/nvidia && sha256sum nvidia*.ko.xz) > /usr/share/nvidia/sem-diag/SIGNED-MODULES.sha256
printf 'options nvidia_drm sem_diag=1\n' > /usr/lib/modprobe.d/nvidia-sem-diag.conf
printf 'kargs = ["nvidia_drm.sem_diag=1"]\n' > /usr/lib/bootc/kargs.d/02-nvidia-sem-diag.toml
depmod -a "$k"
# /root is a symlink into /var, whose runtime directories are absent in OCI.
if [[ ! -d /var/roothome ]]; then mkdir -p /var/roothome; created_roothome=1; fi
dracut --no-hostonly --kver "$k" --reproducible --zstd --add ostree -f "/usr/lib/modules/$k/initramfs.img"
chmod 0600 "/usr/lib/modules/$k/initramfs.img"
lsinitrd -m "/usr/lib/modules/$k/initramfs.img" > "$work/initramfs-modules"
grep -qx ostree "$work/initramfs-modules"
lsinitrd "/usr/lib/modules/$k/initramfs.img" > "$work/initramfs-list"
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    grep -Fq "$module.ko.xz" "$work/initramfs-list"
done
grep -Fq nvidia-sem-diag.conf "$work/initramfs-list"
# Keep only the certificate's public fingerprint as signing provenance.
openssl x509 -inform DER -in "$cert" -noout -fingerprint -sha256 > /usr/share/nvidia/sem-diag/SIGNING-CERT.txt
