#!/bin/bash
# gpu-switch.sh - Vereinigtes GPU-Hot-Switch Skript
# Unterstützt: nvidia, radeon, nvidia-current

###############################################################################
# KONFIGURATION - Hier alle Pfade und Adressen anpassen
###############################################################################

# PCI-Adressen der GPU-Geräte (Primary + Audio)
PCI_GPU_PRIMARY="0000:04:00.0"
PCI_GPU_AUDIO="0000:04:00.1"

# PCI-Adresse für Subordinate Reset
PCI_RESET_SUBORDINATE="0000:03:00.0"

# Globale PCI-Pfad-Variablen (für alle sysfs-Zugriffe)
SYSFS_PCI_DEVICES="/sys/bus/pci/devices"
SYSFS_PCI_DRIVERS="/sys/bus/pci/drivers"
SYSFS_PCI_RESCAN="/sys/bus/pci/rescan"

###############################################################################
# DRIVER NAME - Wähle deinen GPU-Treiber (automatisch für /dev/xxx Pfade)
###############################################################################
# Mögliche Werte: nvidia, radeon, nvidia-current
DRIVER_NAME="nvidia"

# Treiber-Namen für PCI-Binding
DRIVER_PCI="${DRIVER_NAME}"
DRIVER_VFIO="vfio-pci"
DRIVER_SND_HDA="snd_hda_intel"

# GPU-Erkennungsmuster für nvidia-smi -L (nur bei DRIVER_NAME=nvidia*)
GPU_MODEL_PATTERN="4060 Ti"

# Konflikt-Prüfung - Prozesse die vor dem Switch beendet werden müssen
# Als Arrays definiert für einfache Erweiterbarkeit
CONFLICT_PROCESS_HOST=("qemu-x86_64")    # Läuft noch? -> Host-Switch blockieren
CONFLICT_PROCESS_VM=("lm-studio")        # Läuft noch? -> VM-Switch blockieren

# Xorg Compute Apps trennen (optional, auskommentiert)
# DISCONNECT_XORG=true

###############################################################################
# ROOT-PRÜFUNG
###############################################################################

if [[ "$EUID" -ne 0 ]]; then
    echo "❌ Dieses Script muss als root ausgeführt werden." >&2
    echo "   Bitte mit: sudo $(basename "$0") $*" >&2
    exit 1
fi

###############################################################################
# HILFSFUNKTIONEN
###############################################################################

get_gpu_index() {
    # Dynamische GPU-Index-Ermittlung (jedes Mal neu!)
    local gpu_id
    if [ -n "$GPU_MODEL_PATTERN" ]; then
        gpu_id=$(nvidia-smi -L 2>/dev/null | grep "$GPU_MODEL_PATTERN" | head -1)
    else
        gpu_id=$(nvidia-smi -L 2>/dev/null | head -1)
    fi

    if [ -z "$gpu_id" ]; then
        echo "FEHLER: GPU nicht gefunden!" >&2
        return 1
    fi

    # Extrahiere "GPU X" -> X
    local index=$(echo "$gpu_id" | grep -o "GPU [0-9]*" | grep -o "[0-9]*")

    if [ -z "$index" ]; then
        echo "FEHLER: GPU-Index konnte nicht ermittelt werden!" >&2
        return 1
    fi

    # Gibt den Index zurück (immer frisch!)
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
    # Ermittelt den aktuell verwendeten Treiber für die GPU
    lspci -k -s "$PCI_GPU_PRIMARY" 2>/dev/null | grep "driver in use" | awk '{print $NF}'
}

check_process_running() {
    # Prüft ob einer der Prozesse im Array läuft
    local -a processes=("$@")
    for process_name in "${processes[@]}"; do
        if pgrep -x "$process_name" > /dev/null 2>&1; then
            echo "$process_name"  # Gibt den laufenden Prozess zurück
            return 0  # Running
        fi
    done
    return 1  # Not running
}

show_warning() {
    local title="$1"
    local text="$2"
    if command -v zenity &> /dev/null; then
        zenity --warning --title="$title" --text="$text" --width=300
    else
        echo "⚠️  WARNUNG: $text"
    fi
}

###############################################################################
# HAUPTFUNKTIONEN
###############################################################################

# Wartet bis ein sysfs-Pfad existiert (expect="yes") oder verschwindet (expect="no").
# Bricht nach 5 Sekunden mit Fehler ab.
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

# Prüft ob der GPU-Treiber die GPU wirklich initialisiert hat (nicht nur Symlink da).
# nvidia*: echter PCIe-Query via nvidia-smi (Timeout 5s gegen GPU-Hang).
# radeon/andere: DRM-Node in sysfs prüfen – erscheint nur bei erfolgreicher Initialisierung.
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

# Fallback: PCIe Secondary-Bus-Reset + remove/rescan + rebind Host-Treiber.
# Wird aktiviert wenn verify_gpu_functional() nach normalem Bind scheitert.
# reset_subordinate ist invasiv (resettet ALLE Devices am Parent-Bus).
_host_fallback_reset() {
    echo "⚠️  Fallback: reset_subordinate wird ausgeführt (GPU nach VM-Nutzung nicht responsiv)..."

    # Treiber zuerst sauber lösen (Fehler ignorieren – Device evtl. schon tot)
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/unbind"     > /dev/null 2>&1 || true
    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_SND_HDA/unbind" > /dev/null 2>&1 || true

    # Invasiver Secondary-Bus-Reset des Parent-Bridges
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_RESET_SUBORDINATE/reset_subordinate" > /dev/null || {
        echo "❌ reset_subordinate fehlgeschlagen – Kernel-Support fehlt?" >&2
        return 1
    }

    # Nach Bus-Reset Config-Space neu einlesen: remove + rescan
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_GPU_AUDIO/remove"   > /dev/null 2>&1 || true
    echo 1 | tee "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY/remove" > /dev/null 2>&1 || true

    wait_sysfs "Device entfernt nach Reset" \
        "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY" "no" || return 1

    echo 1 | tee "$SYSFS_PCI_RESCAN" > /dev/null

    # Neu binden
    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_SND_HDA/bind" > /dev/null 2>&1 || true
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/bind"     > /dev/null 2>&1 || true

    wait_sysfs "$DRIVER_PCI Bind GPU (nach Reset)" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/$PCI_GPU_PRIMARY" "yes" || return 1
}

switch_to_host() {
    local current_driver
    current_driver=$(get_current_driver)

    # Prüfe ob Treiber bereits beim Host ist
    if [[ "$current_driver" == *"$DRIVER_PCI"* ]]; then
        echo "✅ Treiber bereits beim HOST ($current_driver)"
        return 0
    fi

    # Konflikt-Prüfung für Host-Switch (prüft alle Prozesse im Array)
    local running_process
    if running_process=$(check_process_running "${CONFLICT_PROCESS_HOST[@]}"); then
        show_warning "GPU Switch" "$running_process läuft noch! Bitte zuerst beenden."
        return 1
    fi

    echo "🔄 GPU zum HOST wechseln..."

    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/unbind" > /dev/null 2>&1 || true
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/unbind" > /dev/null 2>&1 || true

    # Warten bis vfio-pci das primäre Device tatsächlich freigegeben hat
    wait_sysfs "vfio-pci Unbind GPU" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/$PCI_GPU_PRIMARY" "no" || return 1

    # An GPU-Treiber binden (primär) und Audio an snd_hda_intel
    echo "$PCI_GPU_AUDIO"   | tee "$SYSFS_PCI_DRIVERS/$DRIVER_SND_HDA/bind" > /dev/null 2>&1 || true
    echo "$PCI_GPU_PRIMARY" | tee "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/bind"     > /dev/null 2>&1 || true

    # Warten bis der Host-Treiber den Symlink gesetzt hat
    wait_sysfs "$DRIVER_PCI Bind GPU" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_PCI/$PCI_GPU_PRIMARY" "yes" || return 1

    # Echter Funktionstest: Treiber muss GPU wirklich initialisiert haben
    if ! verify_gpu_functional; then
        echo "⚠️  GPU antwortet nicht – starte Fallback-Reset..."
        _host_fallback_reset || return 1
        if ! verify_gpu_functional; then
            echo "❌ GPU nach reset_subordinate immer noch nicht funktional!" >&2
            return 1
        fi
        echo "✅ Fallback erfolgreich."
    fi

    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        local GPU_INDEX
        GPU_INDEX=$(get_gpu_index) || return 1
        nvidia-smi -i "$GPU_INDEX" -pm 1 2>/dev/null
        echo "✅ GPU beim Host! (Index: $GPU_INDEX)"
    else
        echo "✅ GPU beim Host!"
    fi
}

switch_to_vm() {
    # Konflikt-Prüfung für VM-Switch (prüft alle Prozesse im Array)
    local running_process
    if running_process=$(check_process_running "${CONFLICT_PROCESS_VM[@]}"); then
        show_warning "GPU Switch" "$running_process läuft noch! Bitte zuerst beenden."
        return 1
    fi
    
    echo "🔄 GPU zur VM wechseln..."

    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        local GPU_INDEX
        GPU_INDEX=$(get_gpu_index) || return 1
        nvidia-smi -i "$GPU_INDEX" -pm 0 2>/dev/null

        # Optional: Xorg Compute Apps trennen (sanft mit SIGTERM, dann SIGKILL)
        if [ "${DISCONNECT_XORG:-false}" = "true" ]; then
            echo "Trenne Xorg von GPU..."
            nvidia-smi -i "$GPU_INDEX" --query-compute-apps=pid --format=csv,noheader 2>/dev/null | while read pid; do
                [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
                sleep 0.5
                [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
            done
        fi
    fi

    # PCIe Hotplug: Device entfernen und neu scannen (statt invasivem Reset)
    # HINWEIS: Wenn das nicht funktioniert, kann als Fallback der originale Parent-Reset verwendet werden:
    #   echo 1 | tee $SYSFS_PCI_DEVICES/$PCI_RESET_SUBORDINATE/reset_subordinate > /dev/null
    # Dieser reset_subordinate ist invasiv und sollte nur bei Problemen eingesetzt werden!
    echo 1 | tee $SYSFS_PCI_DEVICES/$PCI_GPU_AUDIO/remove > /dev/null 2>&1 || true
    echo 1 | tee $SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY/remove > /dev/null 2>&1 || true

    # Warten bis das primäre Device aus sysfs verschwunden ist
    wait_sysfs "PCI Device entfernt" \
        "$SYSFS_PCI_DEVICES/$PCI_GPU_PRIMARY" "no" || return 1

    # Rescan - vfio-pci bindet jetzt automatisch!
    echo 1 | tee $SYSFS_PCI_RESCAN > /dev/null

    # Warten bis vfio-pci das Device nach dem Rescan übernommen hat
    wait_sysfs "vfio-pci Bind GPU" \
        "$SYSFS_PCI_DRIVERS/$DRIVER_VFIO/$PCI_GPU_PRIMARY" "yes" || return 1

    echo "✅ GPU bei VM!"
}

###############################################################################
# HILFE
###############################################################################

show_help() {
    cat << EOF
Verwendung: $(basename "$0") [OPTIONEN]

Optionen:
  --to-host     GPU zum Host wechseln (bindet an nvidia/radeon)
  --to-vm       GPU zur VM wechseln (vfio-pci Passthrough)
  --help        Diese Hilfe anzeigen
  --detect      Aktuelle Treiber-Konfiguration anzeigen

Beispiele:
  $(basename "$0") --to-host
  $(basename "$0") --to-vm
EOF
}

show_detection() {
    echo "=== GPU Switch Konfiguration ==="
    echo "PCI Primary: $PCI_GPU_PRIMARY"
    echo "PCI Audio:   $PCI_GPU_AUDIO"
    echo "Treiber:     $(get_current_driver)"
    if [[ "$DRIVER_NAME" == nvidia* ]]; then
        echo "GPU Index:   $(get_gpu_index 2>/dev/null || echo 'N/A')"
    fi
    echo ""
    echo "=== GPU Info ==="
    get_gpu_info
}

###############################################################################
# HAUPTPROGRAMM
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
            echo "Unbekannte Option: $1"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
