# gpu-hot-switch

A shell script for hot-switching a GPU between a Linux host and a KVM/QEMU virtual machine using VFIO passthrough — without rebooting.

Supports NVIDIA drivers (`nvidia`, `nvidia-current`) and AMD (`radeon`, `amdgpu`).

## How it works

**Host → VM** (`--to-vm`):
1. Disables NVIDIA persistence mode (nvidia only)
2. Removes the GPU from the PCI bus (`/remove`)
3. Rescans — `vfio-pci` claims the device automatically

**VM → Host** (`--to-host`):
1. Unbinds from `vfio-pci` (triggers FLR/PM reset)
2. Binds to the host GPU driver
3. Verifies the GPU is actually responding (real PCIe query, not just sysfs symlink)
4. If the GPU is unresponsive: automatic fallback via `reset_subordinate` + remove/rescan + rebind

All waits are signal-based (sysfs polling, 100 ms interval) with a hard 5-second timeout per step — no blind `sleep` calls.

## Files

| File | Description |
|------|-------------|
| `gpu-switch.sh` | German messages |
| `gpu-switch.en.sh` | English messages |

## Configuration

Edit the top section of the script:

```bash
# PCI addresses — find yours with: lspci -D | grep -i vga
PCI_GPU_PRIMARY="0000:04:00.0"
PCI_GPU_AUDIO="0000:04:00.1"

# Parent bridge for reset_subordinate fallback
PCI_RESET_SUBORDINATE="0000:03:00.0"

# Driver: nvidia, nvidia-current, radeon, amdgpu
DRIVER_NAME="nvidia"

# GPU model filter for nvidia-smi (leave empty to use first GPU)
GPU_MODEL_PATTERN="4060 Ti"

# Processes that must be stopped before switching
CONFLICT_PROCESS_HOST=("qemu-x86_64")
CONFLICT_PROCESS_VM=("lm-studio")
```

## Usage

```bash
chmod +x gpu-switch.en.sh

# Switch GPU to host
sudo ./gpu-switch.en.sh --to-host

# Switch GPU to VM
sudo ./gpu-switch.en.sh --to-vm

# Show current driver state
./gpu-switch.en.sh --detect
```

## Requirements

- Linux kernel with VFIO support (`vfio-pci` module loaded)
- `vfio-pci` pre-configured to claim your GPU IDs (via `options vfio-pci ids=...` in modprobe or `driver_override`)
- `sudo` access for sysfs writes
- `nvidia-smi` for NVIDIA GPUs
- `lspci` (from `pciutils`)
- Optional: `zenity` for graphical conflict warnings

## Fallback: reset_subordinate

If the GPU does not respond after returning from the VM (e.g. after a VM crash or GPU hang), the script automatically triggers a PCIe Secondary Bus Reset on the parent bridge. This resets **all devices** on that bus segment, so be aware of side effects if other devices share the same bridge.

The parent bridge address is configured via `PCI_RESET_SUBORDINATE`. Find yours with:

```bash
lspci -tv | grep -B1 "$(lspci | grep -i vga | cut -d' ' -f1)"
```

## License

MIT
