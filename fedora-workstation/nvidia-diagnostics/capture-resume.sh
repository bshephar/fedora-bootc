#!/usr/bin/env bash
set -euo pipefail
seconds=${1:-120}
[[ $seconds =~ ^[0-9]+$ ]] && (( seconds >= 5 && seconds <= 600 )) || { echo 'Duration must be 5..600 seconds'; exit 2; }
(( EUID == 0 )) || { echo 'Run with sudo'; exit 2; }
[[ $(cat /sys/module/nvidia_drm/parameters/sem_diag 2>/dev/null) == Y ]] || {
  echo 'Patched NVIDIA DRM driver is not loaded with sem_diag=1; do not suspend.'; exit 1;
}
base=$(cd -- "$(dirname -- "$0")" && pwd)/work/captures
mkdir -p "$base"
out=$(mktemp -d "$base/live-$(date +%Y%m%d-%H%M%S)-XXXX")
chmod 700 "$out"
instance=/sys/kernel/tracing/instances/gpu-investigation-$$
bpfpid=
snapshot() {
  local phase=$1
  date --iso-8601=ns > "$out/$phase-time.txt"
  for card in 0 1; do timeout 5 cat "/sys/kernel/debug/dri/$card/state" > "$out/$phase-card$card.txt" 2>/dev/null || true; done
  timeout 5 cat /sys/kernel/debug/dma_buf/bufinfo > "$out/$phase-dmabuf.txt" 2>/dev/null || true
}
cleanup() {
  local result=$?
  trap - EXIT INT TERM
  set +e
  echo "$result" > "$out/exit-status.txt"
  if [[ -n $bpfpid ]]; then kill -INT "$bpfpid" 2>/dev/null || true; wait "$bpfpid" 2>/dev/null || true; fi
  if [[ -d $instance ]]; then
    echo 0 > "$instance/tracing_on"
    cat "$instance/trace" > "$out/events.txt"
    cat "$instance"/per_cpu/cpu*/stats > "$out/buffer-stats.txt"
    echo 0 > "$instance/events/enable"
    rmdir "$instance"
  fi
  [[ -f $out/after-time.txt ]] || snapshot interrupted-final
  date --iso-8601=ns > "$out/end-time.txt"
  journalctl -k -b --since "$started" --no-pager > "$out/kernel.txt"
  journalctl -k -b -o short-monotonic --no-pager > "$out/kernel-entire-boot.txt"
  grep SEM_DIAG "$out/kernel-entire-boot.txt" > "$out/semaphore-diagnostics.txt" || true
  echo "Capture saved: $out"
}
started=$(date --iso-8601=seconds)
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir "$instance"
echo 0 > "$instance/tracing_on"
if grep -qw mono "$instance/trace_clock"; then echo mono > "$instance/trace_clock"; fi
cat "$instance/trace_clock" > "$out/trace-clock.txt"
cat /proc/sys/kernel/random/boot_id > "$out/boot-id.txt"
cat /proc/cmdline > "$out/cmdline.txt"
cat /proc/driver/nvidia/version > "$out/nvidia-version.txt"
echo 512 > "$instance/buffer_size_kb"
for event in power/suspend_resume power/device_pm_callback_start power/device_pm_callback_end xe/xe_sched_job_timedout xe/xe_sched_job_set_error xe/xe_sched_job_ban xe/xe_tlb_inval_fence_timeout gpu_scheduler/drm_sched_job_add_dep gpu_scheduler/drm_sched_job_done dma_fence/dma_fence_signaled; do
  if [[ -f $instance/events/$event/enable ]]; then echo 1 > "$instance/events/$event/enable"; fi
done
cat > "$out/probes.bt" <<'BPF'
kprobe:nvidia_drm:__nv_drm_convert_in_fences { @conversions = count(); }
kretprobe:nvidia_drm:__nv_drm_convert_in_fences /retval != 0/ {
  printf("conversion_failure mono_ns=%llu pid=%d comm=%s ret=%d\n", nsecs, pid, comm, (int32)retval);
  @errors[(int32)retval] = count();
}
kprobe:nvidia_drm:__nv_drm_plane_fence_cb { @callbacks = count(); }
BPF
bpftrace "$out/probes.bt" > "$out/nvidia-probes.txt" 2>&1 &
bpfpid=$!
for attempt in {1..20}; do
  grep -q '^Attached 3 probes' "$out/nvidia-probes.txt" && break
  kill -0 "$bpfpid" 2>/dev/null || { cat "$out/nvidia-probes.txt"; exit 1; }
  sleep 1
done
grep -q '^Attached 3 probes' "$out/nvidia-probes.txt" || { echo 'Probes did not become ready'; exit 1; }
echo 1 > "$instance/tracing_on"
snapshot before
echo "READY: recording for $seconds seconds. Suspend and resume now, keeping the monitor connected. Output: $out"
sleep "$seconds"
snapshot after
