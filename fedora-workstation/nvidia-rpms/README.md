# Local NVIDIA RPM builds

Build NVIDIA **620.73.04** for **Fedora 45**, using RPM Fusion's userspace
packaging and Mock configurations, plus the **full NVIDIA open-gpu-kernel-modules
Git sources** for the custom akmod. Userspace and GSP firmware still come from the
matching `.run` release through checksum-verified RPM Fusion source archives.
The adapted akmod builds both OS-agnostic objects and kernel interfaces from
source; it does not reuse the installer's prebuilt kernel objects.
The RPM builder never installs a driver on the host, publishes packages, or
deploys/reboots the machine. The main bootc Containerfile now consumes the completed
RPM repository through an additional build context (see below).

## Git kernel source policy

Every `prepare` or `build` fetches NVIDIA's `main` into a separate bare cache and
exports a resolved commit. `--open-repo` defaults to
`~/Code/open-gpu-kernel-modules`; its Git objects are reused when available, but
its index, branch, remotes, and working tree are never modified. Local patches,
untracked files, and unresolved conflicts are **not** included. Without that
checkout, the builder clones NVIDIA directly. `--open-ref pinned` instead fetches
the reviewed commit in `packages.json` for a reproducible rebuild.

The Git `version.mk` must match the pinned userspace version. A newer upstream
release fails closed until all packaging commits, the manifest version, and the
image defaults have been reviewed/updated together. This is deliberately not an
unattended upgrade of arbitrary RPM Fusion specs.

The custom akmod embeds the full Git archive and builds with the top-level
`make modules` target during the image's exact-kernel akmods transaction. Its
release includes `git<12-character-SHA>` so the image cannot accidentally select
an official installer-source akmod. The only retained source patch is RPM
Fusion's open-module temporary-file-path default; proprietary-source patches and
GPU-based closed/open selection are removed. Existing image suspend settings
remain in place.

`repo/open-kernel-build.json` records the Git commit, archive SHA512 and packaging
pins; the image preserves it at `/usr/share/nvidia/open-kernel-build.json`.
The completed repository also includes the checksum-verified full Git archive
`open-gpu-kernel-modules.tar.gz`, used by the opt-in linux-next build. Source
archives/specs are also retained alongside SRPMs and logs. This provenance
is not a substitute for signing/trusting the local RPM repository.

## Build environment

Use a disposable **Fedora x86_64 VM or a conventional Fedora build host** with
RPM Fusion Free and Nonfree enabled. Do **not** install these tools with DNF on
the deployed immutable bootc host. A GPU and Secure Boot signing key are not
needed to build these RPMs.

On the build host:

```sh
sudo dnf install git python3 mock mock-rpmfusion-free mock-rpmfusion-nonfree \
    rpm createrepo_c
sudo usermod -aG mock "$USER"
```

Log out and back in for group membership to apply. Mock requires privileged
chroot operations; membership of `mock` is effectively root-equivalent. Use a
trusted/disposable builder. An ordinary rootless Podman container is **not** a
drop-in replacement for this setup. For this bootc workstation, use the rootful
privileged Podman workflow below instead of installing tools on the host.

The installed configurations must include:

- `/etc/mock/fedora+rpmfusion_nonfree-45-x86_64.cfg`
- `/etc/mock/fedora+rpmfusion_nonfree-45-i386.cfg`

Allow several GB for source archives, build roots, RPMs, and logs, and network
access to GitHub, RPM Fusion, Fedora mirrors, and any bootstrap image registry
used by Mock. Python 3.11+ is required.

## Podman builder on a bootc host

From `fedora-workstation/`, the same sequence is:

```sh
just rpms-status
just rpms
```

`just rpms` prepares the pinned open-module commit, then builds in the
privileged container. It does not install a driver, publish RPMs, or reboot.
`OPEN_REF=main` fetches NVIDIA `main` and fails closed when `version.mk` does
not match the pinned userspace version. The manual equivalent is:

```sh
sudo podman build -f nvidia-rpms/Containerfile \
    -t localhost/nvidia-rpm-builder:45 nvidia-rpms
# Prepare on the host first to reuse ~/Code/open-gpu-kernel-modules without
# exposing or relabelling that checkout in a privileged container.
python3 nvidia-rpms/build.py prepare --work-dir "$PWD/nvidia-rpms/work/git-build"
sudo podman run --name nvidia-rpm-build --privileged --network=host \
    --pids-limit=4096 -v "$PWD/nvidia-rpms:/workspace:Z" \
    localhost/nvidia-rpm-builder:45 python3 build.py build \
    --work-dir /workspace/work/git-build
```

This is a **trusted, root-equivalent builder**, not a security sandbox. It mounts
only the RPM workspace, not the host root, Podman socket, credentials, or MOK keys.
Mock uses simple chroot isolation with bootstrap disabled inside this container;
package builds use RPM Fusion's Fedora 45 configuration/specs. Logs/results
are root-owned on the host. Keep the stopped container for diagnostics; use another
container name or explicitly remove that stopped container before rerunning.
No `bootc usroverlay` is needed.

## Commands

Run from this directory as the unprivileged build user:

```sh
# Optional: just clone the pinned packaging and download/check source archives.
python3 build.py prepare

# Prepare sources, build all SRPMs/RPMs, then create a local DNF repository.
python3 build.py build
```

Use `--work-dir /path/to/storage` to relocate downloads and results. Only one
invocation can use a work directory at a time. Each build gets a new result
directory to prevent Mock's success markers from silently reusing stale builds.
Source downloads are reused only after checksum verification. Modified packaging
checkouts are rejected rather than overwritten. Container-created work files may
be root-owned; use a fresh `--work-dir` for unprivileged preparation rather than
changing ownership of previous builds.

### Outputs

```text
work/
  sources/<package>/              # pinned Git checkouts and verified archives
  results/f45-615.78.08-<unique>/
    packages.json                # input manifest for this build
    *.cfg                        # Mock configuration wrappers
    srpms/<package>/             # source RPMs and SRPM build logs
    x86_64/results/.../           # Mock binary-build results and logs
    i686/results/.../             # 32-bit build results and logs
    repo/                        # binary RPMs + repodata/ for DNF
    SHA512SUMS                   # binary RPM checksums
```

A repository is reported as ready only after both architectures complete and the
required packages/version are checked. Failure leaves logs and partial results
for diagnosis; do not consume a partial build. `SHA512SUMS` is an integrity
manifest, **not** a cryptographic signature or a dependency-resolution test.

## Relationship to RPM Fusion's workflow

[`packages.json`](packages.json) pins the commits from RPM Fusion's packaging
repositories on GitHub (not floating `master` or an edited copy of the specs):

| Packaging repository | Purpose | Binary build targets |
| --- | --- | --- |
| [xorg-x11-drv-nvidia](https://github.com/rpmfusion/xorg-x11-drv-nvidia) | Userspace, firmware, CUDA utilities, kernel source | x86_64 + i686 |
| [nvidia-modprobe](https://github.com/rpmfusion/nvidia-modprobe) | Device/module helper | x86_64 |
| [nvidia-persistenced](https://github.com/rpmfusion/nvidia-persistenced) | Persistence daemon | x86_64 |
| [nvidia-settings](https://github.com/rpmfusion/nvidia-settings) | Settings application | x86_64 |
| [nvidia-kmod](https://github.com/rpmfusion/nvidia-kmod) | akmod/kmod recipe, adapted to full Git source | x86_64 |

The helper:

1. Fetches the exact packaging commits and checks their `Version:` fields.
2. Fetches archives from RPM Fusion's **lookaside cache**, verifying each against
   the SHA512 in the pinned `sources` file. This uses the same URL convention and
   hashes as [`rfpkg sources`](https://github.com/rpmfusion-infra/rfpkg/blob/master/rfpkg/lookaside.py),
   without requiring RPM Fusion maintainer credentials or `rfpkg` on the host.
   All declared archives are downloaded, including the aarch64 `.run` needed to
   assemble a complete userspace SRPM; no aarch64 RPM build is performed.
3. Uses `mock --buildsrpm` with RPM Fusion's Fedora 45 Nonfree configuration.
   A wrapper adds `kmodtool` to the x86_64 build root because the kernel spec
   invokes it even while parsing the spec for an SRPM build.
4. Stages an adapted `nvidia-kmod` spec and full Git archive outside the clean
   packaging checkout. Uses `mock --chain` to build the x86_64 set. The custom
   akmod no longer consumes `xorg-x11-drv-nvidia-kmodsrc`; that package remains in
   the userspace RPM outputs but is not the source used for module compilation.
5. Rebuilds the userspace SRPM with the RPM Fusion `i386` configuration and
   explicit `i686` RPM target, supplying the multilib libraries needed by Steam.
   Disables RPM Fusion and Cisco repositories only for this build: their public
   i386 metalinks have returned 404. Fedora's i686 Koji buildroot supplies all
   dependencies needed by the userspace repackaging spec.
6. Collects the binary RPMs, checks required outputs, and runs `createrepo_c`.

The userspace packaging and Mock configs follow RPM Fusion's local workflow;
the kernel recipe is locally adapted and carries a distinct Git-derived release.
This does **not** reproduce RPM Fusion's Koji infrastructure,
signing service, or release gating. Userspace specs retain the upstream epoch
and release; the kernel recipe retains the epoch but changes the release.
These are **locally built, unsigned RPMs**, not official RPM Fusion binaries.
A future official RPM with identical NEVRA may differ in contents.

Packaging sources are pinned, but buildroot dependencies and installed Mock
configurations are not snapshot-pinned. Preserve the result logs to record what
was used; do not assume byte-for-byte reproducibility. For another driver
version, review/update **all five commits and the version together**. Do not bump
only `nvidia-kmod`. The 615.71.09 Fedora 44 RPM set and bootc image were built
successfully on 2026-09-11. Future upstream specs can introduce dependencies not
yet available in the target Fedora release.

## Bootc image build

The main `../Containerfile` consumes the completed `repo/` as the named
`nvidia_rpms` build context, installs explicit NVIDIA versions, and permits
unsigned packages only for that temporary local repository. The RPM archives are
read-only mounted in the signing transaction, not copied into an image layer.

The image build command, enrolled-key check, and publish/stage steps are in
[`../README.md`](../README.md). A plain `podman build` fails because the context
and both MOK secrets are required. Substitute another completed `repo/` there
using the completed 620.73.04 result. Historical 615.78.08 repositories require
explicit version/commit overrides and do not contain the new full-archive output.

Integration considerations:

- Make this repository available inside the image build and explicitly request
  the matching version of the NVIDIA packages, including `-libs.i686` and
  `-cuda-libs.i686`. Let DNF resolve dependencies; do not install every RPM with a
  wildcard (that can pull in unwanted Xorg/power-management subpackages).
- Keep the NVIDIA installation transaction inside the existing secret-mounted
  signing step. Continue running `akmods` for the **image kernel**, with open
  modules required, then validate the module versions/signatures and regenerate
  the initramfs. The akmod RPM itself is not a prebuilt module for this laptop.
- Never pass the MOK private key to this RPM builder. RPM package signing is
  separate from Secure Boot module signing in the image build. For distribution,
  sign RPMs and configure trust for your own RPM signing key. For a private local
  experiment only, a narrowly scoped unsigned local repository is possible;
  don't disable signature checks on Fedora/RPM Fusion repositories globally.
- Review the new RPM Fusion power-management defaults against our custom
  suspend services before deploying. A newer package is not proof the suspend
  failure is fixed.
- Preserve the current deployment for rollback and test dependency resolution,
  module loading, graphics/Steam, and suspend before promoting the image.

The Git SHA build argument invalidates the module-build layer when source
changes and must match the repository provenance. Rebuilding only the bootc
image does **not** fetch Git: run the RPM builder first to refresh sources.

### Historical verified build: 2026-09-11 (installer-source modules)

- Completed RPM repository: `work/results/f44-615.71.09-g_rkva0n/repo/`
  (16 RPMs, all SHA512 checks passed).
- Local image: `ghcr.io/bshephar/fedora-bootc:44`, image ID
  `82c4e1bbb7de3d149f1fb863c2cdb0188e9fc1146015a571c1746bae336828b7`.
- Image kernel: `7.2.4-200.fc44.x86_64`; matching NVIDIA 615.71.09 userspace,
  multilib libraries, firmware and open modules. All five modules match the
  enrolled G16 MOK signer and key ID. Build-time initramfs checks passed; no MOK
  key/certificate files remain in the image's akmods directories.
- `bootc container lint`: 9 passed, 1 skipped, 4 warnings (runtime-directory
  contents, NordVPN sysusers entry, logs, and `/var` tmpfiles coverage).
  Dracut emitted xattr-copy warnings but succeeded and passed initramfs checks.
- Logs: `work/builder-image.log`, `work/rpm-build.log` (initial i686 failure),
  `work/rpm-i686.log` (successful retry), `work/bootc-build.log`, and
  `work/bootc-verification.log`.
- This is a **local build only**, not a pushed image or staged/booted update.
  Actual GPU loading and suspend still require reboot/deployment testing.

Generated files under `work/` are ignored by Git. Keep signing keys and registry
credentials out of this directory and out of version control.

## Verified Git-source build: 2026-11-04

- NVIDIA **615.78.08**, upstream commit
  `ca2d03e6fafd4d4b56b383497d931c25b283bfcf`.
- Fedora **45** x86_64 + i686 RPM build completed (16 RPMs); all output SHA512
  checks passed. Output: `work/git-615.78.08/results/f45-615.78.08-v95f1jo8/repo/`.
- Packaged Git-source akmod compiled successfully via `akmodsbuild` in an isolated,
  network-disabled container based on the existing Fedora 45 bootc image, against
  `7.2.11-300.fc45.x86_64`. All five modules report 615.78.08 and matching vermagic;
  four main modules report `Dual MIT/GPL`, peermem `Dual BSD/GPL`.
- No enrolled signing key was supplied to that compile test. The complete new
  bootc image, enrolled-MOK signing, initramfs and runtime suspend checks remain
  to be verified. Nothing was pushed, deployed, or installed on the host.
- Diagnostic containers retained: `nvidia-git-rpm-build-f45-6157808` and
  `nvidia-git-kernel-check-6157808`. The latter's first compile succeeded; an
  accidental second start stopped immediately because its temporary directories
  already existed. The successful kmod RPM was preserved under
  `/var/tmp/nvidia-git-kernel-results-6157808/`.
- 13 unit tests pass. The existing operator Git checkout remains untouched.

## Verified bootc rebuild: 2026-11-23

- Local image: `ghcr.io/bshephar/fedora-bootc:45`, image ID
  `2bcc28a1ef138678fc945a78384bfa7dcb725443dc9fe188bed93ecf740a5983`.
- Image kernel: `7.3.4-300.fc45.x86_64`; NVIDIA 615.78.08 userspace, multilib
  libraries, firmware, and Git-source open modules from
  `ca2d03e6fafd4d4b56b383497d931c25b283bfcf`. All five modules match the enrolled
  G16 MOK signer and key ID. Build-time initramfs checks passed; no MOK private
  key remains in the image.
- `bootc container lint`: 10 passed, 1 skipped, 4 warnings. Dracut emitted the
  known nonfatal `/root` install error; explicit initramfs checks passed.
- Logs: `work/bootc-build-20261123T134817.log` and
  `work/bootc-verification-20261123T134817.log`.
- Local build only. Not pushed, staged, or rebooted. The previous local image
  remains available untagged as `74d2560befce`.

## Verified bootc rebuild: 2026-11-16

- Local image: `ghcr.io/bshephar/fedora-bootc:45`, image ID
  `74d2560befcef17aedb4a71cef2f5d2eac89ea01e3939bf4f9b3b7980c203ff7`.
- Image kernel: `7.3.3-300.fc45.x86_64`; NVIDIA 615.78.08 userspace, multilib
  libraries, firmware, and Git-source open modules from
  `ca2d03e6fafd4d4b56b383497d931c25b283bfcf`. All five modules match the enrolled
  G16 MOK signer and key ID. Build-time initramfs checks passed; no MOK private
  key remains in the image.
- `bootc container lint`: 10 passed, 1 skipped, 4 warnings. Dracut emitted the
  known nonfatal `/root` install error; explicit initramfs checks passed.
- Logs: `work/bootc-build-20261116T082217.log` and
  `work/bootc-verification-20261116T082217.log`.
- Local build only. Not pushed, staged, or rebooted. The previous local image
  remains available untagged as `3112b9a28c2e`.

## Tests (no network, Mock, or root needed)

```sh
python3 -m unittest discover -s tests -v
```
