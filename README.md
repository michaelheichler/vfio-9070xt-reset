# AMD Radeon RX 9070 XT (Navi 48) — VFIO Reset-Bug Workaround

Verified 2026-05-20 on a Sapphire Nitro+ RX 9070 XT against Linux 7.0.9 (CachyOS), QEMU 11.0.0, libvirt 12.3.0, OVMF (edk2 from April 2026). May apply more broadly across RDNA 4 / Navi 48 cards (e.g. RX 9070, RX 9060 XT).

## TL;DR

Add this between **amdgpu unbind** and **vfio-pci bind** in your libvirt start hook (or equivalent), with `$GPU_PCI` set to your GPU's BDF (e.g. `0000:03:00.0`):

```bash
if [[ -w /sys/bus/pci/devices/$GPU_PCI/resource2_resize ]]; then
    echo 8 > /sys/bus/pci/devices/$GPU_PCI/resource2_resize 2>/dev/null
    sleep 1
fi
```

That's it. The full hook is in `examples/libvirt-start-hook.sh`.

## The problem

On a host with the 9070 XT (Navi 48), running the daily desktop on amdgpu and handing the card to a VFIO Windows guest via libvirt hooks:

- The **first** VM start after each host reboot displays correctly — OVMF GOP outputs, Windows boots, monitors show signal.
- The **second** and every subsequent VM start in the same host-boot session comes up with a completely black display (no signal). The guest itself is running — QEMU sits at 99 % CPU, the vTPM gets PCRs extended, the VFIO log shows clean FLR/Secondary-Bus-Reset cycles — but no monitor receives a signal.
- Killing the VM brings the GPU back to amdgpu cleanly every time. The host display always returns. Only the VFIO/OVMF path is broken.

This is the AMD "reset bug" pattern: amdgpu does its own deep init from scratch so it doesn't care about residual GPU state, but OVMF GOP relies on a cleaner baseline that FLR / PCIe Secondary Bus Reset don't fully restore on Navi 48.

## Why `vendor-reset` doesn't apply

`gnif/vendor-reset` is the classic Polaris/Vega workaround. It is **not** an option for Navi 48:

- The upstream `device-db.h` covers Polaris 10/11/12, Vega 10/20, Navi 10/12/14, and MI100 — not Navi 48 / device ID `0x7550`.
- Active forks (`jaminmc/vendor-reset`, `lok0919/vendor-reset@navi-32`) only extend coverage up to Navi 32 / RX 7800 XT. No published fork yet supports Navi 48.
- The AUR `vendor-reset-dkms-git` build also fails on kernel ≥ 6.13: `fatal error: 'asm/unaligned.h' file not found` (the header was renamed to `<linux/unaligned.h>`).

## The workaround

Between the moment amdgpu releases the GPU and the moment vfio-pci claims it, write `8` to the GPU's `resource2_resize` sysfs node:

```bash
echo 8 > /sys/bus/pci/devices/<GPU_BDF>/resource2_resize
```

- `8` is `log₂(256 MiB)`, which matches the 9070 XT's current BAR2 size — **no actual resize happens**.
- The kernel still goes through the full PCI ReBAR re-programming sequence: disables the BAR, re-encodes the size capability, re-enables.
- That re-programming cycle is what clears the stuck state. Pure FLR and PCIe Secondary Bus Reset don't trigger this code path.
- The kernel refuses ReBAR writes if the device has a driver bound, so the write **must** happen with no driver attached (after `echo $BDF > /sys/bus/pci/drivers/amdgpu/unbind`, before vfio-pci binds).

Verified: with this single line added, repeated VM stop/start cycles work in the same host boot session — no more "first run only" limitation.

## Integration into a libvirt hook

See `examples/libvirt-start-hook.sh` for an anonymized full start script. The relevant block sits between the audio + GPU amdgpu unbind and the vfio-pci `drivers_probe`:

```bash
# Unbind amdgpu cleanly (with a watchdog if Display teardown ever hangs)
echo "$GPU_PCI" > /sys/bus/pci/drivers/amdgpu/unbind

# Navi 48 reset-bug workaround: force a BAR re-enumeration while the device
# has no driver attached. The size doesn't change — the write itself is the fix.
if [[ -w /sys/bus/pci/devices/$GPU_PCI/resource2_resize ]]; then
    echo 8 > /sys/bus/pci/devices/$GPU_PCI/resource2_resize
    sleep 1
fi

# Now bind to vfio-pci (driver_override pattern)
echo vfio-pci > /sys/bus/pci/devices/$GPU_PCI/driver_override
echo "$GPU_PCI" > /sys/bus/pci/drivers_probe
```

If you run a non-libvirt workflow (raw QEMU, Proxmox snippets, virsh-without-hooks), the same write is what matters — adapt the surrounding plumbing to your setup.

## Why we think it works (hypothesis)

Speculative but consistent with the observed behaviour:

- FLR and PCIe Secondary Bus Reset reset the device's PCIe link state, but not necessarily the PSP firmware's view of display init.
- amdgpu probes the GPU through a deeper sequence (PSP boot → SMU init → display controller init → BAR programming) that the PSP firmware treats as a fresh power-on path.
- The `resource2_resize` write forces the kernel to re-execute the BAR programming portion of that sequence in isolation, even though the size doesn't change. That re-program is apparently enough to put the PSP/display block back into the state OVMF GOP expects.

If anyone has a more rigorous explanation (or a trace showing exactly which register is the load-bearing one), open an issue — we'd love to know.

## Tested

- Host: CachyOS, kernel `7.0.9-1-cachyos`
- GPU: Sapphire Nitro+ Radeon RX 9070 XT (Navi 48, vendor `0x1002`, device `0x7550`)
- QEMU 11.0.0, libvirt 12.3.0, OVMF (edk2-ovmf as of April 2026)
- Repeated VM start/stop cycles within a single host boot

Reports from RX 9060 XT users on Proxmox forums suggest the same approach works for that card too. Other RDNA 4 SKUs (RX 9070, 9070 GRE) most likely also benefit but are untested here.

## References

- Proxmox forum: [AMD GPU passthrough & reset hookscript that works through guest shutdowns](https://forum.proxmox.com/threads/amd-gpu-passthrough-reset-hookscript-that-works-through-guest-shutdowns.177138/)
- Proxmox forum: [[WORKING] Amd RX 9070xt support](https://forum.proxmox.com/threads/working-amd-rx-9070xt-support.163370/)
- Proxmox forum: [AMD RX 7800/9070 XT vendor-reset?](https://forum.proxmox.com/threads/amd-rx-7800-9070-xt-vendor-reset.179010/)
- Level1Techs forum: [VFIO Pass through working on 9070XT](https://forum.level1techs.com/t/vfio-pass-through-working-on-9070xt/227194)
- TrueNAS forum: [VFIO Passthrough on a 9070XT](https://forums.truenas.com/t/vfio-passthrough-on-a-9070xt/36045)
- `gnif/vendor-reset` (for historical context, does not cover Navi 48): https://github.com/gnif/vendor-reset

## License

GPL-2.0-or-later — see `LICENSE`.
