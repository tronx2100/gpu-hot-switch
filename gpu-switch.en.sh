#!/bin/bash
# gpu-switch.en.sh - GPU Hot-Switch Script (English)
# Supports: nvidia, radeon, nvidia-current

###############################################################################
# CONFIGURATION - Adjust all paths and addresses here
###############################################################################

# PCI addresses of the GPU devices (Primary + Audio)
PCI_GPU_PRIMARY="0000:04:00.0"
PCI_GPU_AUDIO="0000:04:00.1"

# PCI address for subordinate reset
PCI_RESET_SUBORDINATE="0000:03:00.0"

# Global PCI path variables (used for all sysfs access)
SYSFS_PCI_DEVICES="/sys/bus/pci/devices"
SYSFS_PCI_DRIVERS="/sys/bus/pci/drivers"
SYSFS_PCI_RESCAN="/sys/bus/pci/rescan"

###############################################################################
# DRIVER NAME - Choose your GPU driver
###############################################################################
# Possible values: nvidia, radeon, nvidia-current
DRIVER_NAME="nvidia"

# Driver names for PCI binding
DRIVER_PCI="${DRIVER_NAME}"
DRIVER_VFIO="vfio-pci"
DRIVER_SND_HDA="snd_hda_intel"

# GPU detection pattern for nvidia-smi -L (only used when DRIVER_NAME=nvidia*)
GPU_MODEL_PATTERN="4060 Ti"

# Conflict check - processes that must be stopped before switching
# Defined as arrays for easy extensibility
CONFLICT_PROCESS_HOST=("qemu-x86_64")    # Still running? -> block host switch
CONFLICT_PROCESS_VM=("lm-studio")        # Still running? -> block VM switch

# Disconnect Xorg compute apps before VM switch (optional, uncomment to enable)
# DISCONNECT_XORG=true

###############################################################################
# ROOT CHECK
###############################################################################

if [[ "$EUID" -ne 0 ]]; then
    echo "❌ This script must be run as root." >&2
    echo "   Please use: sudo $(basename "$0") $*" >&2
    exit 1
fi

###############################################################################
# HELPER FUNCTIONS
###############################################################################

get_gpu_index() {
    local gpu_id
    if [ -n "$GPU_MODEL_PATTERN" ]; then
        gpu_id=$(nvidia-smi -L 2>/dev/null | grep "$GPU_MODEL_PATTERN" | head -1)
    else
        gpu_id=$(nvidia-smi -L 2>/dev/null | head -1)
    fi

    if [ -z "$gpu_id" ]; then
        echo "ERROR: GPU not found!" >&2
        return 1
    fi

    local index=$(echo "$gpu_id" | grep -o "GPU [0-9]*" | grep -o "[0-9]*")

    if [ -z "$index" ]; then
        echo "ERROR: Could not determine GPU index!" >&2
        return 1
    fi

    echo "$index"
}

get_gpu_info() {
    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        nvidia-smi -L 2>/dev/null
    else
        lspci -k -s "$PCI_GPU_PRIMARY" 2>/dev/null
    fi
}

get_current_driver() {
    lspci -k -s "$PCI_GPU_PRIMARY" 2>/dev/null | grep "driver in use" | awk '{print $NF}'
}

check_process_running() {
    local -a processes=("$@")
    for process_name in "${processes[@]}"; do
        if pgrep -x "$process_name" > /dev/null 2>&1; then
            echo "$process_name"
            return 0
        fi
    done
    return 1
}

show_warning() {
    local title="$1"
    local text="$2"
    if command -v zenity &> /dev/null; then
        zenity --warning --title="$title" --text="$text" --width=300
    else
        echo "⚠️  WARNING: $text"
    fi
}

###############################################################################
# MAIN FUNCTIONS
###############################################################################

# Polls a sysfs path until it exists (expect="yes") or disappears (expect="no").
# Aborts with an error after 5 seconds.
wait_sysfs() {
    local description="$1"
    local path="$2"
    local expect="$3"   # "yes" | "no"
    local timeout_s=5
    local deadline=$(( $(date +%s) + timeout_s ))

    while true; do
        if [[ "$expect" == "yes" && -e "$path" ]]; then
            return 0
        elif [[ "$expect" == "no" && ! -e "$path" ]]; then
            return 0
        fi
        if (( $(date +%s) >= deadline )); then
            echo "⏱️  Timeout (${timeout_s}s): $description" >&2
            return 1
        fi
        sleep 0.1
    done
}

# Verifies that the GPU driver has actually initialized the GPU (not just the sysfs symlink).
# nvidia*: real PCIe query via nvidia-smi (5s timeout to catch GPU hangs).
# radeon/other: checks for DRM node in sysfs — only appears on successful initialization.
verify_gpu_functional() {
    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        local gpu_index
        gpu_index=$(get_gpu_index) || return 1
        timeout 5 nvidia-smi -i "$gpu_index" \
            --query-gpu=name --format=csv,noheader > /dev/null 2>&1
    else
        ls "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY/drm/" 2>/dev/null | grep -q "^card"
    fi
}

# Fallback: PCIe Secondary Bus Reset + remove/rescan + rebind host driver.
# Triggered when verify_gpu_functional() fails after the normal bind.
# reset_subordinate is invasive — it resets ALL devices on the parent bus.
_host_fallback_reset() {
    echo "⚠️  Fallback: running reset_subordinate (GPU unresponsive after VM use)..."

    # Cleanly detach drivers first (ignore errors — device may already be dead)
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/unbind"     > /dev/null 2>&1 || true
    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_SND_HDA/unbind" > /dev/null 2>&1 || true

    # Invasive secondary bus reset on the parent bridge
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_RESET_SUBORDINATE/reset_subordinate" > /dev/null || {
        echo "❌ reset_subordinate failed — kernel support missing?" >&2
        return 1
    }

    # Re-read config space after bus reset: remove + rescan
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_GPU_AUDIO/remove"   > /dev/null 2>&1 || true
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY/remove" > /dev/null 2>&1 || true

    wait_sysfs "Device removed after reset" \
        "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY" "no" || return 1

    echo 1 | tee "$SYSFS_PCI_RESCAN" > /dev/null

    # Rebind
    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_SND_HDA/bind" > /dev/null 2>&1 || true
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/bind"     > /dev/null 2>&1 || true

    wait_sysfs "$DRIVER_PCI bind GPU (after reset)" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/$PCI_GPU_PRIMARY" "yes" || return 1
}

switch_to_host() {
    local current_driver
    current_driver=$(get_current_driver)

    # Check if driver is already on the host
    if [[ "$current_driver" == *"$DRIVER_PCI"* ]]; then
        echo "✅ Driver already on HOST ($current_driver)"
        return 0
    fi

    # Conflict check for host switch
    local running_process
    if running_process=$(check_process_running "${CONFLICT_PROCESS_HOST[@]}"); then
        show_warning "GPU Switch" "$running_process is still running! Please stop it first."
        return 1
    fi

    echo "🔄 Switching GPU to HOST..."

    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/unbind" > /dev/null 2>&1 || true
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/unbind" > /dev/null 2>&1 || true

    # Wait until vfio-pci has actually released the primary device
    wait_sysfs "vfio-pci unbind GPU" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/$PCI_GPU_PRIMARY" "no" || return 1

    # Bind to host GPU driver (primary) and audio to snd_hda_intel
    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_SND_HDA/bind" > /dev/null 2>&1 || true
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/bind"     > /dev/null 2>&1 || true

    # Wait until the host driver has set the symlink
    wait_sysfs "$DRIVER_PCI bind GPU" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/$PCI_GPU_PRIMARY" "yes" || return 1

    # Real functional test: driver must have fully initialized the GPU
    if ! verify_gpu_functional; then
        echo "⚠️  GPU not responding — starting fallback reset..."
        _host_fallback_reset || return 1
        if ! verify_gpu_functional; then
            echo "❌ GPU still not functional after reset_subordinate!" >&2
            return 1
        fi
        echo "✅ Fallback successful."
    fi

    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        local GPU_INDEX
        GPU_INDEX=$(get_gpu_index) || return 1
        nvidia-smi -i "$GPU_INDEX" -pm 1 2>/dev/null
        echo "✅ GPU on host! (Index: $GPU_INDEX)"
    else
        echo "✅ GPU on host!"
    fi
}

switch_to_vm() {
    # Conflict check for VM switch
    local running_process
    if running_process=$(check_process_running "${CONFLICT_PROCESS_VM[@]}"); then
        show_warning "GPU Switch" "$running_process is still running! Please stop it first."
        return 1
    fi

    echo "🔄 Switching GPU to VM..."

    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        local GPU_INDEX
        GPU_INDEX=$(get_gpu_index) || return 1
        nvidia-smi -i "$GPU_INDEX" -pm 0 2>/dev/null

        # Optional: disconnect Xorg compute apps (graceful SIGTERM, then SIGKILL)
        if [ "${DISCONNECT_XORG:-false}" = "true" ]; then
            echo "Disconnecting Xorg from GPU..."
            nvidia-smi -i "$GPU_INDEX" --query-compute-apps=pid --format=csv,noheader 2>/dev/null | while read pid; do
                [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
                sleep 0.5
                [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
            done
        fi
    fi

    # PCIe hotplug: remove device and rescan (avoids invasive reset)
    # NOTE: If this does not work, the parent bus reset can be used as a fallback:
    #   echo 1 | tee $SYSFS_PCI_DEVICES/$PCI_RESET_SUBORDINATE/reset_subordinate > /dev/null
    # reset_subordinate is invasive and should only be used as a last resort!
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_GPU_AUDIO/remove"   > /dev/null 2>&1 || true
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY/remove" > /dev/null 2>&1 || true

    # Wait until the primary device has disappeared from sysfs
    wait_sysfs "PCI device removed" \
        "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY" "no" || return 1

    # Rescan — vfio-pci will now bind automatically
    echo 1 | tee "$SYSFS_PCI_RESCAN" > /dev/null

    # Wait until vfio-pci has claimed the device after rescan
    wait_sysfs "vfio-pci bind GPU" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/$PCI_GPU_PRIMARY" "yes" || return 1

    echo "✅ GPU on VM!"
}

###############################################################################
# HELP
###############################################################################

show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --to-host     Switch GPU to host (bind to nvidia/radeon)
  --to-vm       Switch GPU to VM (vfio-pci passthrough)
  --help        Show this help
  --detect      Show current driver configuration

Examples:
  $(basename "$0") --to-host
  $(basename "$0") --to-vm
EOF
}

show_detection() {
    echo "=== GPU Switch Configuration ==="
    echo "PCI Primary: $PCI_GPU_PRIMARY"
    echo "PCI Audio:   $PCI_GPU_AUDIO"
    echo "Driver:      $(get_current_driver)"
    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        echo "GPU Index:   $(get_gpu_index 2>/dev/null || echo 'N/A')"
    fi
    echo ""
    echo "=== GPU Info ==="
    get_gpu_info
}

###############################################################################
# MAIN
###############################################################################

main() {
    if [ $# -eq 0 ]; then
        show_help
        exit 1
    fi

    case "$1" in
        --to-host)
            switch_to_host
            ;;
        --to-vm)
            switch_to_vm
            ;;
        --help|-h)
            show_help
            ;;
        --detect)
            show_detection
            ;;
        *)
            echo "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
