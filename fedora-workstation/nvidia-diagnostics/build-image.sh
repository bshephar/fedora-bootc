#!/usr/bin/env bash
set -euo pipefail
base=$(cd -- "$(dirname -- "$0")" && pwd)
workspace=$(dirname "$base")
: "${NVIDIA_MOK_KEY:?Set the path to the enrolled signing private key}"
: "${NVIDIA_MOK_CERT:?Set the path to its DER certificate}"
cd "$base"
sha256sum --check work/modules.sha256
python3 - "$base" <<'PY'
from pathlib import Path
import hashlib,json,shutil,sys
base=Path(sys.argv[1]); out=base/'work/image-inputs';out.mkdir(exist_ok=True)
validation=json.loads((base/'VALIDATION.json').read_text())
assert hashlib.sha256((base/'0001-display-semaphore-diagnostics.patch').read_bytes()).hexdigest()==validation['patch_sha256']
for module in ['nvidia','nvidia-modeset','nvidia-drm','nvidia-uvm','nvidia-peermem']:
 shutil.copy2(base/f'work/source/kernel-open/{module}.ko',out/f'{module}.ko')
for name in ['VALIDATION.json','0001-display-semaphore-diagnostics.patch','install-in-image.sh']:
 shutil.copy2(base/name,out/name)
(out/'SHA256SUMS').write_text(''.join(f'{hashlib.file_digest(p.open("rb"),"sha256").hexdigest()}  {p.name}\n' for p in sorted(out.iterdir()) if p.name!='SHA256SUMS'))
PY
patch_sha=$(sha256sum 0001-display-semaphore-diagnostics.patch | cut -d' ' -f1)
input_sha=$(sha256sum work/image-inputs/SHA256SUMS | cut -d' ' -f1)
image=${NVIDIA_DIAG_IMAGE:-ghcr.io/bshephar/fedora-bootc:45-sem-diag-615.71.09-${patch_sha:0:12}-r2}
# This mokutil release returns 1 for an already enrolled certificate.
enrollment_status=0
enrollment=$(sudo -n env LC_ALL=C mokutil --test-key "$NVIDIA_MOK_CERT" 2>&1) || enrollment_status=$?
printf '%s\n' "$enrollment"
[[ $enrollment_status -le 1 && $enrollment == "$NVIDIA_MOK_CERT is already enrolled" ]]
sudo -n chcon -Rt container_file_t work/image-inputs
sudo -n podman build --pull=never --target semaphore-diagnostics \
    --build-arg NVIDIA_DIAG_PATCH_SHA256="$patch_sha" \
    --build-arg NVIDIA_DIAG_INPUT_SHA256="$input_sha" \
    --build-context nvidia_diag_modules="$base/work/image-inputs" \
    --secret id=nvidia_mok_key,src="$NVIDIA_MOK_KEY" \
    --secret id=nvidia_mok_cert,src="$NVIDIA_MOK_CERT" \
    -f "$workspace/Containerfile" -t "$image" "$workspace" \
    2>&1 | tee work/image-build.log
sudo -n podman run --rm -i --entrypoint /bin/bash "$image" \
    < verify-image.sh 2>&1 | tee work/image-verification.log
printf 'Verified image: %s\nNo push, switch or reboot performed by this script.\n' "$image"
