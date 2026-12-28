# Fedora bootc workstation

This builds a Fedora Silverblue bootc image for this laptop. It is not a plain
`podman build`: the final layer compiles and signs NVIDIA modules from a local
RPM repository, using an already enrolled MOK key pair supplied as build secrets.

`podman build` with no extra arguments fails because `Containerfile` requires
the `nvidia_rpms` build context and the `nvidia_mok_key` / `nvidia_mok_cert`
secrets. Do not copy the private key into the build context or an image layer.

The default target is `workstation` (Fedora kernel). Refresh that image from
the latest Fedora 45 container with `just build`. It does not compile a kernel,
and it does not push, stage, or reboot. The experimental
[`linux-next` target](linux-next/README.md) is a separate test image; do not
publish it with `just publish`. The opt-in `semaphore-diagnostics` target is
also separate; see [`nvidia-diagnostics/README.md`](nvidia-diagnostics/README.md).

## Prerequisites

- [`just`](https://github.com/casey/just). It is not installed in the image. A
  static binary at `~/.local/bin/just` is enough.
- A completed local NVIDIA RPM repository, including `repodata/` and
  `open-kernel-build.json`. Build that first with
  [`nvidia-rpms/README.md`](nvidia-rpms/README.md). Rebuilding only this image
  does not fetch NVIDIA Git sources.
- The matching enrolled MOK private key and DER certificate. `just check`
  confirms enrollment. This `mokutil` reports that an already enrolled
  certificate is enrolled and exits 1. A missing or mismatched key fails the
  image build.
- Passwordless `sudo` for `podman` and `mokutil`. Publishing also needs
  `./auth`, which `sudo podman` reads. Do not copy that file into the image.

## Build

From this directory:

```sh
just check    # MOK, RPM repo, and sudo. No network.
just plan     # pull the latest Fedora base and print the resolved kernel and tag
just build    # local dated image, then bootc container lint
```

`just build` pulls `quay.io/fedora-ostree-desktops/silverblue:45`, selects the
newest completed local RPM repository, copies it to a fresh container-readable
directory, and builds the `workstation` target. The local tag is
`ghcr.io/bshephar/fedora-bootc:45-YYYYMMDD`. The stable `:45` tag is not moved
until `just publish`.

Optional overrides:

```sh
NVIDIA_VERSION=620.73.04 just build
RPM_REPO=/absolute/path/to/completed/repo just build
NVIDIA_MOK_KEY=/path/to/enrolled-key.priv NVIDIA_MOK_CERT=/path/to/enrolled-cert.der just build
```

`KERNEL_VERSION` reuses an already recorded tree under
`~/linux-next-kernels/<release>/{modules,headers}`. A missing kernel is not
compiled implicitly. Leave it unset for a normal laptop refresh.

The Git commit build argument must match `open-kernel-build.json`; a changed
commit invalidates the module layer. Do not build the same tag twice at once;
the build takes a lock. The known Dracut message
`installing '/root' to '/root'` is nonfatal when the build continues and the
explicit initramfs checks pass.

The implementation is [`linux-next/build-image.sh`](linux-next/build-image.sh).
It remains usable without `just`.

## Publish

A local tag does not update the laptop. After the build and verification pass,
publish the dated tag and the stable tag this machine tracks, then stage the
registry image. Neither command reboots:

```sh
just verify
just publish
just stage
```

`just publish` pushes `ghcr.io/bshephar/fedora-bootc:45-YYYYMMDD` with
`./auth`, then points `ghcr.io/bshephar/fedora-bootc:45` at that image and
pushes it. It refuses linux-next and diagnostic tags. Pass an explicit dated
tag if today's default is wrong.

`just stage` runs `bootc upgrade` against the registry `:45` tag. It does not
deploy an unpublished local image, and it does not reboot. The staged
deployment is applied on the next reboot. Keep the current deployment until
GPU, graphics, and suspend have been checked. If a deployment is already
staged, inspect `just status` before `just stage replace`.

## Other components

These are local only. None of them moves `:45` or reboots the laptop.

```sh
just all             # pinned RPMs, latest Fedora image, and pinned linux-next
just rpms-status     # pinned NVIDIA version and builder image
just rpms            # pinned open modules plus RPM Fusion userspace
just linux-next-plan # pinned linux-next commit, patch, and RPM repo
just linux-next      # compile that pinned test image
```

`just all` runs those builds in order and points both images at the RPM
repository just produced. It stops on the first failure. It does not float
linux-next HEAD, publish, stage, reboot, or build the diagnostic image.

`just rpms` does not fetch latest `open-gpu-kernel-modules`. `OPEN_REF=main`
tries NVIDIA `main` and fails unless `version.mk` matches `packages.json`.
`just linux-next` compiles the commit pinned in `Containerfile`, not
linux-next HEAD. A new upstream commit needs the pin and compatibility patch
updated together.

`just diag-modules` and `just diag-image` are the opt-in semaphore diagnostic
path. They are not a laptop refresh. See
[`nvidia-diagnostics/README.md`](nvidia-diagnostics/README.md).

## Laptop power

The G16 power policy is in [`power/`](power/) and copied into the image by
`Containerfile`. `/usr` copies apply on every bootc upgrade. `/etc/tuned` and
`/etc/asusd` are defaults for a new install; bootc keeps a local edit.

What the image sets:

- TuneD `asus-g16-battery` while on battery: Quiet platform profile,
  `balance_power` EPP, 10s audio PM, Powertop's writeback and NMI watchdog
  sysctls. AC balanced stays on the stock TuneD profile. `asusd` still moves
  the firmware profile to Balanced on AC and holds the charge limit at 80%.
- Runtime PM for the NVMe drive, Intel GNA, PMT, and shared SRAM.
- NVIDIA `DynamicPowerManagement=0x03` and `power/control=auto`, so the dGPU
  can enter RTD3 when nothing has it open. Suspend still uses the procfs
  notifier and preserved video memory. S0ix is left disabled.
- `thermald`, `intel_lpmd`, `tuned`, and `tuned-ppd` enabled.

Intentionally not applied from Powertop:

- USB autosuspend of the ITE `0b05:19b6` device. That is the ASUS keyboard
  and Aura controller.
- PCI runtime PM for Wi-Fi, VMD, SPI, DTT, and the host bridge. Wi-Fi power
  saving has correlated with roam stalls on this laptop; WoWLAN stays off.
- A 1s HDA timeout. The CS35L56 amp clicks; the timeout stays at 10s.
- `supergfxd`. It is installed but not enabled. A wrong mode can force the
  dGPU off. Hyprland and hyprpaper currently hold `/dev/nvidia*`, so the GPU
  cannot sleep during that session even with runtime PM set to `auto`.

These files do not change the running deployment. Build, publish, and stage
an image, then reboot, before they apply. `just build` does not do that.
