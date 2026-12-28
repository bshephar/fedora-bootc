# linux-next NVIDIA compatibility test image

Experimental laptop image, explicitly selected with `--target linux-next`.
The default `workstation` target retains Fedora's kernel. Do not replace the
stable `:45` registry tag with this test image.

## Pinned inputs (resolved 2026-11-25)

- linux-next: `3dd8c790a7b7027abdd568e36db5e82ffaea7c77`.
- NVIDIA open modules: `a4b95f6a2db0bba10ccaccef79190a3c18dcf14a`, **620.73.04**.
- Matching 620.73.04 userspace, multilib and GSP firmware from the local RPM
  builder. All five packaging commits are pinned in `../nvidia-rpms/packages.json`.
- Patch: `../nvidia-linux-next-compat.patch`; its SHA256 is required at build time.

The build starts with Fedora's kernel configuration, retaining laptop storage,
filesystem and graphics drivers. Debug info/BTF, Rust and module compression are
disabled for this test build. It embeds only the enrolled **public** MOK certificate,
signs the PE kernel and every module using secret-mounted key material, and enables
module signature enforcement and integrity lockdown. It verifies signatures,
NVIDIA versions/vermagic and initramfs contents. These checks do **not** prove
that the firmware/shim boot path or GPU resume works; that requires laptop testing.

The Fedora kernel and NVIDIA akmod RPMs are removed from this experimental target;
the custom kernel is not RPM-managed and has no runtime build tree. Update it only
by replacing the whole bootc image. Keep a separate known-good deployment.

## Build

First prepare/build the pinned RPM set using `../nvidia-rpms/README.md`, with
`--open-ref pinned`. The completed repository must include both
`open-kernel-build.json` and `open-gpu-kernel-modules.tar.gz` (new builder output).
The wrapper checks RPM checksums and MOK enrollment, prepares a private build
context, builds locally and runs image verification/lint. From `fedora-workstation/`:

```sh
just linux-next-plan
just linux-next
```

That compiles the commit pinned in `Containerfile`, not linux-next HEAD, and
tags `ghcr.io/bshephar/fedora-bootc:45-linux-next-YYYYMMDD`. It does not push
or reboot. The manual equivalent is:

```sh
bash linux-next/build.sh /absolute/path/to/completed/repo \
    /path/to/enrolled-key.priv /path/to/enrolled-cert.der
```

Alternatively, use the root README's procedure to copy that repository to a fresh
`RPM_CONTEXT` with a container-readable SELinux label, then build explicitly:

```sh
NVIDIA_VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$RPM_CONTEXT/open-kernel-build.json")
NVIDIA_OPEN_COMMIT=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["open_kernel_modules"]["commit"])' "$RPM_CONTEXT/open-kernel-build.json")
PATCH_SHA256=$(sha256sum nvidia-linux-next-compat.patch | cut -d' ' -f1)
TEST_IMAGE=ghcr.io/bshephar/fedora-bootc:45-linux-next-20261129
sudo podman build --target linux-next \
    --build-context nvidia_rpms="$RPM_CONTEXT" \
    --build-arg NVIDIA_VERSION="$NVIDIA_VERSION" \
    --build-arg NVIDIA_OPEN_COMMIT="$NVIDIA_OPEN_COMMIT" \
    --build-arg NVIDIA_LINUX_NEXT_PATCH_SHA256="$PATCH_SHA256" \
    --build-arg KERNEL_BUILD_JOBS=8 \
    --secret id=nvidia_mok_key,src=/path/to/enrolled-key.priv \
    --secret id=nvidia_mok_cert,src=/path/to/enrolled-cert.der \
    -t "$TEST_IMAGE" -f Containerfile .
sudo podman run --rm "$TEST_IMAGE" bootc container lint
```

Provenance is recorded at `/usr/share/linux-next/build.json`; the patch and
NVIDIA input manifest remain under `/usr/share/nvidia/`. The test kernel release
includes `-next-test-<12-character-commit>`.

## Verified local build: 2026-11-25

- Tag: `ghcr.io/bshephar/fedora-bootc:45-linux-next-20261125`.
- Image ID: `6f5eeccee39f764e5c92ff2f773086bb1581c5097ca1bcf0853e5a681788510e`.
- Kernel: `7.4.0-rc4-next-20261124-next-test-3dd8c790a7b7`.
- Patch SHA256: `425dd9083513914a77933284f878d94ec51a195845e62c2fbdfae1bb7ed48522`.
- All five NVIDIA 620.73.04 modules match vermagic and enrolled G16 MOK signer.
  PE signature verification, all-module signing, initramfs and private-key absence
  checks passed. `bootc container lint`: 10 passed, 1 skipped, 4 warnings (runtime
  directories, NordVPN sysusers, logs, `/var` tmpfiles coverage).
- Logs: `nvidia-rpms/work/linux-next-{build,lint,verification}-20261125T150029.log`.
- The newer snapshot additionally renamed DMA-BUF sg-table mapping APIs. The patch
  now probes the new names and preserves existing reservation locking. Fixed a
  probe alias placement error found during compilation. Runtime validation remains
  required; the final expanded patch has not yet had a fresh legacy-kernel build.
- Local build only: not pushed, staged or booted. Stable `:45` remains unchanged.

## Operator deployment and validation

Only after the build and image verification pass:

1. Record `sudo bootc status` and pin the known-good booted deployment using
   `sudo ostree admin pin <index>` (identify its index with `ostree admin status`).
   Ensure the boot menu/recovery path is accessible before testing.
2. Publish the **separate test tag** with `sudo podman push --authfile ./auth "$TEST_IMAGE"`.
3. Explicitly switch using `sudo bootc switch "$TEST_IMAGE"`. A plain
   `bootc upgrade` follows the existing stable tag, not this test tag.
4. Inspect the staged deployment, then reboot when ready. Do not discard the
   known-good deployment. If boot/graphics fails, select it from the boot menu.
5. Confirm `uname -r`, `nvidia-smi`, `modinfo nvidia`, Secure Boot state and
   `/sys/kernel/security/lockdown`. Check the kernel journal for signature
   failures, NVIDIA Xids, oopses and lockups.
6. Exercise read/seek operations on NVIDIA procfs files, normal GPU rendering,
   external displays and fence-heavy workloads. Test suspend/resume through the
   existing systemd integration; do not issue arbitrary procfs writes or unload
   modules while the graphical session is using them.
7. Capture pre/post-suspend kernel journals and the build manifest. Report any
   procfs lifetime warnings, GPU faults, fence stalls or resume failures before
   promoting the patch. A successful compile is not runtime validation.

To leave the experiment, switch back to the known-good stable image reference,
or use `bootc rollback` when the immediately previous deployment is known-good.
Inspect status before either action.

Offline checks:

```sh
python3 -m unittest discover -s linux-next -p 'test_*.py' -v
python3 -m unittest discover -s nvidia-rpms/tests -v
```
