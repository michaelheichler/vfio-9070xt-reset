#!/bin/bash
# Anonymized libvirt start hook demonstrating the Navi 48 BAR2 rewrite cycle.
# Place at /etc/libvirt/hooks/qemu.d/<vm-name>/prepare/begin/start.sh
# and replace the GPU_PCI / APU_PCI / DISPLAY_MANAGER values below.
#
# License: GPL-2.0-or-later
set -e

GPU_PCI="0000:03:00.0"          # ← your RX 9070 XT BDF
GPU_AUDIO_PCI="0000:03:00.1"    # ← GPU HDMI/DP audio function
APU_PCI="0000:74:00.0"          # ← integrated GPU used as host fallback (optional)
HUGEPAGES_NEEDED=33
DISPLAY_MANAGER="plasmalogin.service"   # adapt to sddm / gdm / lightdm / cosmic-greeter / ...

log() { echo "[VFIO-START] $(date '+%H:%M:%S') $1" | tee -a /var/log/vfio-hooks.log; }

# Watchdog helper: run a sysfs write in a child shell, kill after $1 seconds if stuck
sysfs_write_watchdog() {
    local timeout_s="$1" path="$2" value="$3" pid i
    ( echo "$value" > "$path" ) &
    pid=$!
    for ((i=0; i<timeout_s*2; i++)); do
        kill -0 "$pid" 2>/dev/null || { wait "$pid"; return $?; }
        sleep 0.5
    done
    return 1   # still in D-state, caller should fall back to pci-remove
}

# 1. Hugepages
echo "$HUGEPAGES_NEEDED" > /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages

# 2. Stop the host compositor (adapt: KDE/Plasma names below — change for your DE)
systemctl stop "$DISPLAY_MANAGER" 2>/dev/null || true
sleep 1
pkill -TERM -f "kwin_wayland|plasmashell" 2>/dev/null || true
sleep 2
pkill -KILL -f "kwin_wayland|plasmashell" 2>/dev/null || true

# 3. EFI framebuffer (defensive)
echo efi-framebuffer.0 > /sys/bus/platform/drivers/efi-framebuffer/unbind 2>/dev/null || true

# 4. Unbind GPU audio
[[ -e /sys/bus/pci/devices/$GPU_AUDIO_PCI/driver ]] && \
    sysfs_write_watchdog 5 "/sys/bus/pci/drivers/snd_hda_intel/unbind" "$GPU_AUDIO_PCI" || true

# 5. Unbind GPU from amdgpu, with PCI hot-remove fallback if stuck
if [[ -e /sys/bus/pci/devices/$GPU_PCI/driver ]]; then
    if ! sysfs_write_watchdog 20 "/sys/bus/pci/drivers/amdgpu/unbind" "$GPU_PCI"; then
        log "amdgpu unbind hung — falling back to PCI hot-remove"
        sysfs_write_watchdog 10 "/sys/bus/pci/devices/$GPU_PCI/remove" "1" || exit 1
        sysfs_write_watchdog 10 "/sys/bus/pci/rescan" "1" || exit 1
        sleep 2
    fi
fi

# 6. Navi 48 reset-bug workaround — force a BAR2 re-enumeration while unbound.
#    Value 8 = log2(256 MiB) = the card's current BAR2 size. No size change,
#    the write itself is the fix. Required for repeated VM cycles in one host boot.
if [[ -w /sys/bus/pci/devices/$GPU_PCI/resource2_resize ]]; then
    log "Cycling $GPU_PCI BAR2 (Navi 48 reset-bug workaround)"
    echo 8 > /sys/bus/pci/devices/$GPU_PCI/resource2_resize 2>/dev/null || \
        log "  resource2_resize write failed (non-fatal)"
    sleep 1
fi

# 7. Override-first vfio-pci bind
modprobe vfio-pci
for bdf in "$GPU_PCI" "$GPU_AUDIO_PCI"; do
    echo vfio-pci > /sys/bus/pci/devices/$bdf/driver_override 2>/dev/null || true
    echo "$bdf"  > /sys/bus/pci/drivers_probe         2>/dev/null || true
done

GPU_DRV=$(readlink /sys/bus/pci/devices/$GPU_PCI/driver 2>/dev/null | xargs basename 2>/dev/null)
[[ "$GPU_DRV" == "vfio-pci" ]] || { log "ERROR: GPU did not bind to vfio-pci"; exit 1; }

# 8. (Optional) Hand the host display over to an iGPU so SSH/console stays alive
if [[ -e /sys/bus/pci/devices/$APU_PCI ]]; then
    echo "" > /sys/bus/pci/devices/$APU_PCI/driver_override 2>/dev/null || true
    echo "$APU_PCI" > /sys/bus/pci/drivers_probe 2>/dev/null || true
fi
systemctl start "$DISPLAY_MANAGER" 2>/dev/null || true

exit 0
