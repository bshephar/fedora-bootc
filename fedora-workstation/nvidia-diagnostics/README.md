# NVIDIA display semaphore diagnostics

The published diagnostic images through r2 are withdrawn from testing after a NULL dereference in the added fence-name logging.
The working GHCR image has been staged for recovery.
The source patch now omits added fence-member accesses and builds successfully, but requires further review and runtime validation before another deployment.

This is an opt-in diagnostic patch for the hybrid display failure reproduced on NVIDIA 615.71.09 and Fedora kernel 7.2.11-300.fc45.x86_64.
It observes the display semaphore pool without changing slot contents, fence signalling, cancellation, or modeset decisions.
It is not a proposed behavioral fix.

## Source and build

The patch applies to NVIDIA tag `615.71.09`, commit `61dcc93722ecb418bb5f2e00923f05b4b8051dd1`.
The parent Containerfile and nvidia-rpms manifest currently target 615.78.08 and are intentionally unchanged.
Do not combine these diagnostic modules with 615.78.08 userspace or firmware.

Run as the ordinary build user from this directory:

```sh
./build.sh
```

The build checks the exact source commit, refuses unrelated source edits, builds all five modules, verifies module versions and kernel vermagic, and records artifact hashes under `work/`.
`KERNEL_UNAME` can select an installed kernel-devel tree; `BUILD_JOBS` defaults to 4.
The script does not install modules, sign them, rebuild an initramfs, publish an image, or reboot.
Generated sources and modules are ignored by Git.

## Diagnostic records

Enable the read-only load parameter `nvidia_drm.sem_diag=1` when booting a coherent diagnostic image.
It defaults to off.
The patch changes the private DRM/modeset KAPI table and uses the handshake suffix `-sem-diag-v1` to reject mixed patched/unpatched modules before table population.
Both KAPI header copies are included in the patch.

`SEM_DIAG` records include:

- Pool histograms at allocation, suspend entry, resume entry and allocation exhaustion: DONE, NOT_READY (`pending`), READY, and unexpected (`other`) payload counts, plus raw values of slots 0 through 7.
- Reservation tickets and slot indices with fence driver, timeline, context, sequence number, flags and error.
- Callback tickets and fence identity, recorded before releasing the existing fence reference.
- Cancellation paths and conversion/apply failures, with hashed atomic-state pointers to associate reservations with commit attempts.
- Successful NVKMS apply return values, which establish submission acceptance rather than hardware completion.

There are at most 512 detailed records and eight pool snapshots per device per PM phase.
The counters reset at each effective suspend/resume callback.
Tickets persist across phases, so late callbacks can be associated with earlier reservations when the relevant records were retained.
An `events=512` snapshot means detailed logs may be truncated.
Absence of a reservation or callback record is not proof that it did not occur.
State pointer values can be reused after atomic-state destruction; correlate only within their observed lifetime and ordering.

The snapshot is a sequential read, not an atomic view of hardware and callback activity.
No extra device lock is held and no pool contents are reset.
Per-slot values can change during a snapshot.
Raw samples cover only the first eight slots; the histogram covers the whole pool.
The suspend snapshot is taken before NVKMS head teardown; the resume snapshot follows `nvKmsResume()` and precedes DRM output restoration in that callback.
Diagnostic logging and reads can perturb timing.

## Interpreting a reproduction

Compare the last suspend snapshot with resume and exhaustion snapshots from the same GPU.
A large unexpected-value count or a pool-wide payload discontinuity makes restoration/mapping a priority for investigation.
Predominantly READY slots point toward display consumption or teardown, while NOT_READY slots require correlation with their producer fences and callbacks.
Reservations that have no accepted submission require an error-unwind audit, accounting for truncated logs and callback races.
These observations distinguish hypotheses; none alone proves causality or makes a wholesale pool reset safe.

Capture the complete kernel journal alongside the existing scheduler/fence trace, rather than only grepping diagnostic lines.
For review, extract the diagnostic records with:

```sh
journalctl -k -b --no-pager | grep SEM_DIAG
```

## Diagnostic bootc image

The parent Containerfile has an opt-in `semaphore-diagnostics` target.
The default `workstation` target keeps the existing 615.78.08 build.
The diagnostic target derives from the exact booted image digest `sha256:fb1e4497ea897d80867b507ef5e3e3b7f5d4cebb677c2d0977fd19f13f514946`, retaining kernel 7.2.11, userspace and GSP firmware 615.71.09, and the existing suspend integration.
It replaces all five RPM-owned NVIDIA module files with the validated diagnostic build, signs them using build secrets, runs depmod, and regenerates the initramfs.
RPM verification will consequently report changed module payloads; this is an intentional diagnostic image overlay, not a rebuilt kmod RPM release.
Do not force an akmods rebuild in this image, because the installed original source package does not contain this patch.

The parameter is enabled through both `/usr/lib/modprobe.d/nvidia-sem-diag.conf` and the bootc kernel-argument file.
The image carries patch provenance and signed-module checksums under `/usr/share/nvidia/sem-diag/`.
The signing private key is used directly from a build-secret mount and is never copied into an image layer.
The image verification script runs bootc lint and checks that the initramfs contains the same signed modules and diagnostic configuration as the image filesystem.

After `./build.sh`, with the pinned base pulled into rootful Podman storage:

```sh
export NVIDIA_MOK_KEY=/path/to/enrolled-key.priv
export NVIDIA_MOK_CERT=/path/to/enrolled-certificate.der
./build-image.sh
```

Use a dedicated image tag, preserving the normal `:45` release.
The build script verifies artifacts and builds the image; it does not push or stage it.
Publishing and staging, when requested, use the existing registry auth file:

```sh
sudo podman push --authfile ../auth "$IMAGE" "docker://$IMAGE"
sudo bootc switch --retain "$IMAGE"
```

`bootc switch` stages the next boot without rebooting unless `--apply` is supplied.
After reboot, verify `cat /sys/module/nvidia_drm/parameters/sem_diag` reports `Y` and capture the complete kernel journal around one suspend/resume cycle.
The previous booted deployment remains the rollback target.

## Compression correction and capture

The original diagnostic image used XZ CRC64, which user-space tools could read but this kernel rejected with `decompression failed with status 6`.
The `-r2` image uses single-thread XZ with CRC32 and a 1 MiB dictionary.
Image validation now checks CRC32 explicitly for all five modules.
A signed UVM module recompressed with these settings was successfully loaded through `finit_module(..., MODULE_INIT_COMPRESSED_FILE)` on the running kernel.
The earlier CRC64 image must not be used for a suspend/resume comparison.

After booting the corrected image and confirming the external monitor works, run:

```sh
sudo bash capture-resume.sh 300
```

Wait for `READY`, then suspend and resume with the monitor connected.
Let the script finish, or interrupt with Ctrl-C after reproducing the failure; cleanup preserves the trace and final snapshots.
Results are private directories under `work/captures/` and include the complete boot journal, extracted `SEM_DIAG` lines, fence/scheduler events and display snapshots.
The script does not initiate suspend or reboot.
