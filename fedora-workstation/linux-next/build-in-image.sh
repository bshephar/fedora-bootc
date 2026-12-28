#!/usr/bin/bash
# Runs only inside the experimental image build, never on the host.
set -Eeuo pipefail
trap 'echo "linux-next build failed at line $LINENO: $BASH_COMMAND" >&2' ERR
# Even with CONFIG_LOCALVERSION_AUTO=n, setlocalversion adds '+' for a shallow
# untagged checkout unless the make environment explicitly sets LOCALVERSION.
export LOCALVERSION=
: "${LINUX_NEXT_GIT:?}" "${LINUX_NEXT_COMMIT:?}" "${NVIDIA_VERSION:?}"
: "${NVIDIA_OPEN_COMMIT:?}" "${NVIDIA_LINUX_NEXT_PATCH_SHA256:?}"
: "${KERNEL_BUILD_JOBS:=8}"
[[ $LINUX_NEXT_COMMIT =~ ^[0-9a-f]{40}$ ]]
[[ $KERNEL_BUILD_JOBS =~ ^[1-9][0-9]*$ ]]
patch_file=/usr/share/nvidia/linux-next-compat.patch
[[ $(sha256sum "$patch_file" | cut -d' ' -f1) == "$NVIDIA_LINUX_NEXT_PATCH_SHA256" ]]
key=/run/secrets/nvidia_mok_key
cert=/run/secrets/nvidia_mok_cert
key_hash=$(openssl pkey -in "$key" -pubout -outform DER | sha256sum)
cert_hash=$(openssl x509 -inform DER -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum)
[[ $key_hash == "$cert_hash" ]]
signer=$(openssl x509 -inform DER -in "$cert" -noout -subject -nameopt RFC2253 | sed -n 's/^subject=CN=\([^,]*\).*$/\1/p')
sig_key=$(openssl x509 -inform DER -in "$cert" -noout -serial | cut -d= -f2 | sed 's/../&:/g; s/:$//' | tr '[:lower:]' '[:upper:]')
[[ -n $signer && -n $sig_key ]]
mapfile -t fedora_kernels < <(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core)
[[ ${#fedora_kernels[@]} == 1 ]]
fedora_kver=${fedora_kernels[0]}
work=$(mktemp -d /var/tmp/linux-next.XXXXXX)
trap 'rm -rf "$work"' EXIT
src=$work/linux
reuse=${REUSE_KERNEL_RELEASE:-}

# Fail before compiling if the full NVIDIA archive is missing or mismatched.
python3 - "$NVIDIA_VERSION" "$NVIDIA_OPEN_COMMIT" <<'PY'
import hashlib, json, pathlib, sys
repo = pathlib.Path('/run/nvidia-rpms')
m = json.loads((repo / 'open-kernel-build.json').read_text())
assert m['version'] == sys.argv[1]
assert m['open_kernel_modules']['commit'] == sys.argv[2]
with (repo / 'open-gpu-kernel-modules.tar.gz').open('rb') as f:
    assert hashlib.file_digest(f, 'sha512').hexdigest() == m['open_kernel_modules']['archive_sha512']
PY
mkdir "$work/nvidia"
tar -xzf /run/nvidia-rpms/open-gpu-kernel-modules.tar.gz -C "$work/nvidia"
[[ ! -e $work/nvidia/kernel-open/nvidia/nv-kernel.o_binary ]]
patch --batch --fuzz=0 -d "$work/nvidia" -p1 < "$patch_file"
# Match the normal image's RPM Fusion temporary-file default without modifying
# this compatibility patch or importing unrelated proprietary-driver hunks.
printf 'options nvidia NVreg_TemporaryFilePath=/var/tmp\n' \
    > /usr/lib/modprobe.d/nvidia-temporary-file-path.conf

install_reused_kernel() {
    kver=$reuse
    [[ $kver =~ ^[0-9A-Za-z._+-]+$ ]]
    moddir=/usr/lib/modules/$kver
    [[ -f /run/kernel-modules/vmlinuz && -f /run/kernel-modules/modules.dep ]]
    [[ -f /run/kernel-modules/manifest.json && -x /run/kernel-modules/sign-file ]]
    python3 - "$kver" <<'PY'
import json, os, pathlib, sys
m = json.loads(pathlib.Path('/run/kernel-modules/manifest.json').read_text())
assert m['kernel_release'] == sys.argv[1], m
assert m['kernel_commit'] == os.environ['LINUX_NEXT_COMMIT']
assert m['patch_sha256'] == os.environ['NVIDIA_LINUX_NEXT_PATCH_SHA256']
assert m.get('secure_boot')
PY
    cp -a /run/kernel-modules "$moddir"
    rm -f "$moddir/manifest.json" "$moddir/sign-file"
    [[ -f $moddir/vmlinuz && -f $moddir/config && -f $moddir/symvers ]]
    install -m0644 /run/kernel-modules/signing-cert.pem "$work/signing-cert.pem"
    sbverify --cert "$work/signing-cert.pem" "$moddir/vmlinuz"
    # Drop the previous NVIDIA build. The selected driver version is compiled
    # against the imported kernel headers below; in-tree modules stay as signed.
    rm -rf "$moddir/extra/nvidia"
    echo "Reused compiled kernel $kver; NVIDIA modules are rebuilt below."
}

compile_kernel() {
    git init "$src"
    git -C "$src" fetch --depth=1 "$LINUX_NEXT_GIT" "$LINUX_NEXT_COMMIT"
    git -C "$src" checkout --detach FETCH_HEAD
    [[ $(git -C "$src" rev-parse HEAD) == "$LINUX_NEXT_COMMIT" ]]
    cp "/usr/lib/modules/$fedora_kver/config" "$src/.config"
    # Only the PUBLIC certificate is embedded. The private key remains a secret mount.
    openssl x509 -inform DER -in "$cert" -out "$src/certs/test-mok.pem"
    "$src/scripts/config" --file "$src/.config" \
        --set-str LOCALVERSION "-next-test-${LINUX_NEXT_COMMIT:0:12}" \
        --disable LOCALVERSION_AUTO \
        --set-str MODULE_SIG_KEY '' --disable MODULE_SIG_ALL \
        --set-str SYSTEM_TRUSTED_KEYS certs/test-mok.pem \
        --set-str SYSTEM_REVOCATION_KEYS '' \
        --enable MODULE_SIG --enable MODULE_SIG_FORCE --enable MODULE_SIG_SHA512 \
        --enable SYSTEM_TRUSTED_KEYRING --enable EFI_STUB \
        --enable SECURITY_LOCKDOWN_LSM --enable SECURITY_LOCKDOWN_LSM_EARLY \
        --disable LOCK_DOWN_KERNEL_FORCE_NONE --enable LOCK_DOWN_KERNEL_FORCE_INTEGRITY \
        --disable DEBUG_INFO --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES \
        --enable DEBUG_INFO_NONE --disable MODULE_COMPRESS --disable RUST
    make -C "$src" olddefconfig
    for setting in MODULE_SIG MODULE_SIG_FORCE SYSTEM_TRUSTED_KEYRING EFI_STUB LOCK_DOWN_KERNEL_FORCE_INTEGRITY; do
        grep -qx "CONFIG_${setting}=y" "$src/.config"
    done
    grep -qx 'CONFIG_SYSTEM_TRUSTED_KEYS="certs/test-mok.pem"' "$src/.config"
    grep -qx '# CONFIG_MODULE_SIG_ALL is not set' "$src/.config"
    grep -qx '# CONFIG_MODULE_COMPRESS is not set' "$src/.config"
    for setting in BLK_DEV_NVME DM_CRYPT DRM_I915 DRM_XE DRM_AMDGPU; do
        grep -Eq "^CONFIG_${setting}=[ym]$" "$src/.config"
    done
    grep -Eq '^CONFIG_BTRFS_FS=[ym]$' "$src/.config"
    make -C "$src" -j"$KERNEL_BUILD_JOBS" bzImage modules
    kver=$(make -s -C "$src" kernelrelease)
    echo "Built kernel release: $kver"
    [[ $kver == *"-next-test-${LINUX_NEXT_COMMIT:0:12}" ]]
    make -C "$src" modules_install INSTALL_MOD_PATH=/ INSTALL_MOD_STRIP=1 DEPMOD=true
    moddir=/usr/lib/modules/$kver
    install -m0644 "$src/System.map" "$moddir/System.map"
    install -m0644 "$src/.config" "$moddir/config"
    install -m0644 "$src/Module.symvers" "$moddir/symvers"
    sbsign --key "$key" --cert "$src/certs/test-mok.pem" \
        --output "$moddir/vmlinuz" "$src/arch/x86/boot/bzImage"
    sbverify --cert "$src/certs/test-mok.pem" "$moddir/vmlinuz"
    install -m0755 "$src/scripts/sign-file" "$work/sign-file"
    install -m0644 "$src/certs/test-mok.pem" "$work/signing-cert.pem"
}

if [[ -n $reuse ]]; then
    install_reused_kernel
    # NVIDIA's Kbuild needs the kernel headers that produced this module tree.
    # They are not shipped in the runtime image, so the host supplies them.
    [[ -f /run/kernel-headers/Makefile && -f /run/kernel-headers/Module.symvers ]]
    src=/run/kernel-headers
    [[ $(make -s -C "$src" kernelrelease) == "$kver" ]]
else
    compile_kernel
fi

# Full Git build: compiles OS-agnostic objects as well as kernel interfaces.
rm -rf "$moddir/extra/nvidia"
make -C "$work/nvidia" -j"$KERNEL_BUILD_JOBS" modules KERNEL_UNAME="$kver" SYSSRC="$src"
install -d "$moddir/extra/nvidia"
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    install -m0644 "$work/nvidia/kernel-open/$module.ko" "$moddir/extra/nvidia/"
done
# Sign ALL modules, including storage, filesystem and network drivers, after strip.
sign_file=${work}/sign-file
[[ -x $sign_file ]] || sign_file=/run/kernel-modules/sign-file
[[ -x $sign_file ]]
while IFS= read -r -d '' module; do
    "$sign_file" sha512 "$key" "$cert" "$module"
    [[ $(modinfo -F signer "$module") == "$signer" ]]
    [[ $(modinfo -F sig_key "$module" | tr '[:lower:]' '[:upper:]') == "$sig_key" ]]
done < <(find "$moddir" -type f -name '*.ko' -print0)
depmod -a "$kver"
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    [[ $(modinfo -k "$kver" -F version "$module") == "$NVIDIA_VERSION" ]]
    [[ $(modinfo -k "$kver" -F vermagic "$module" | cut -d' ' -f1) == "$kver" ]]
done
[[ $(modinfo -k "$kver" -F license nvidia) == 'Dual MIT/GPL' ]]

# Keep only the selected kernel bootable. This target is deliberately not
# RPM-upgradable; future updates must replace the whole image.
mapfile -t old_rpms < <(rpm -qa --qf '%{NAME} %{NEVRA}\n' | awk '$1 ~ /^kernel($|-core$|-modules($|-)|-devel($|-))/ || $1 ~ /^kmod-nvidia-/ || $1 == "akmod-nvidia" {print $2}')
[[ ${#old_rpms[@]} -gt 0 ]]
rpm -e --nodeps "${old_rpms[@]}"
rm -rf "/usr/lib/modules/$fedora_kver"
# Build trees are not runtime dependencies and contain gigabytes of intermediates.
rm -f "$moddir/build" "$moddir/source"
[[ $(find /usr/lib/modules -name vmlinuz -type f | wc -l) == 1 ]]

install -d /usr/share/linux-next
install -m0644 "$work/signing-cert.pem" /usr/share/linux-next/signing-cert.pem
export kver
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path('/usr/share/linux-next/build.json')
p.write_text(json.dumps({
    'kernel_commit': os.environ['LINUX_NEXT_COMMIT'],
    'kernel_release': os.environ['kver'],
    'kernel_reused': bool(os.environ.get('REUSE_KERNEL_RELEASE')),
    'nvidia_version': os.environ['NVIDIA_VERSION'],
    'nvidia_commit': os.environ['NVIDIA_OPEN_COMMIT'],
    'patch_sha256': os.environ['NVIDIA_LINUX_NEXT_PATCH_SHA256'],
    'secure_boot': 'MOK-signed PE kernel; built-in MOK trust; all modules signed; signature enforcement and integrity lockdown enabled',
}, indent=2) + '\n')
PY
# Explicitly prevent firmware-host-only selection: image must boot after deployment.
dracut --no-hostonly --kver "$kver" --reproducible --zstd --force \
    --add ostree "$moddir/initramfs.img"
chmod 0600 "$moddir/initramfs.img"
lsinitrd -m "$moddir/initramfs.img" > "$work/initramfs-modules"
grep -qx ostree "$work/initramfs-modules"
lsinitrd "$moddir/initramfs.img" > "$work/initramfs-list"
for module in nvidia nvidia-modeset nvidia-drm nvidia-uvm; do
    grep -Fq "$(basename "$(modinfo -k "$kver" -F filename "$module")")" "$work/initramfs-list"
done
grep -Fq nvidia-blacklist-nouveau.conf "$work/initramfs-list"
[[ ! -e /etc/pki/akmods/private/private_key.priv ]]
echo "Verified kernel $kver with NVIDIA $NVIDIA_VERSION; runtime testing still required."
