#!/usr/bin/env bash
# =============================================================================
# meshcore-update.sh
# Checks for newer MeshCore repeater firmware on GitHub and flashes it onto
# a MeshCore node connected via USB serial.
#
# Designed for: Raspberry Pi running Raspbian/Raspberry Pi OS
# Runs via:     systemd on boot (meshcore-update.service)
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Config (overridden by /etc/meshcore-updater/config if it exists)
# ---------------------------------------------------------------------------
CONFIG_FILE="/etc/meshcore-updater/config"
STATE_FILE="/var/lib/meshcore-updater/last_version"
FIRMWARE_DIR="/var/lib/meshcore-updater/firmware"
LOG_FILE="/var/log/meshcore-updater.log"

# Defaults – all overridable via config file
GITHUB_REPO="ripplebiz/MeshCore"          # GitHub owner/repo for releases
HARDWARE_VARIANT=""                        # e.g. heltec_wifi_lora_32_v3  (REQUIRED)
SERIAL_PORT=""                             # e.g. /dev/ttyUSB0 (auto-detected if empty)
SERIAL_BAUD="115200"                       # baud rate for normal serial comms
FLASH_BAUD="460800"                        # baud rate used by esptool during flash
FLASH_ADDRESS="0x0"                        # flash start address for combined image
RETRY_DELAY=30                             # seconds to wait before retrying on transient error
NETWORK_WAIT=60                            # max seconds to wait for network on boot
ESPTOOL="esptool.py"                       # path / name of esptool; override if needed

# ---------------------------------------------------------------------------
# Load user config
# ---------------------------------------------------------------------------
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
fi

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO]  $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN]  $*"; }
err()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $*" >&2; }
die()  { err "$*"; exit 1; }

# ---------------------------------------------------------------------------
# Dependency check
# ---------------------------------------------------------------------------
check_deps() {
    local missing=()
    for cmd in curl jq python3 "$ESPTOOL"; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        die "Missing required tools: ${missing[*]}. Install with: sudo apt install curl jq python3-pip && pip3 install esptool"
    fi
}

# ---------------------------------------------------------------------------
# Wait for network (needed on boot before hitting GitHub API)
# ---------------------------------------------------------------------------
wait_for_network() {
    log "Waiting for network connectivity (max ${NETWORK_WAIT}s)..."
    local elapsed=0
    while ! curl -sf --max-time 5 https://api.github.com > /dev/null 2>&1; do
        sleep 5
        elapsed=$((elapsed + 5))
        if [[ $elapsed -ge $NETWORK_WAIT ]]; then
            die "Network not available after ${NETWORK_WAIT}s. Aborting."
        fi
    done
    log "Network is up."
}

# ---------------------------------------------------------------------------
# Auto-detect USB serial device
# ---------------------------------------------------------------------------
detect_serial_port() {
    if [[ -n "$SERIAL_PORT" ]]; then
        if [[ ! -e "$SERIAL_PORT" ]]; then
            die "Configured SERIAL_PORT=$SERIAL_PORT not found."
        fi
        log "Using configured serial port: $SERIAL_PORT"
        return
    fi

    log "Auto-detecting USB serial port..."
    local candidates=()
    for p in /dev/ttyUSB* /dev/ttyACM*; do
        [[ -e "$p" ]] && candidates+=("$p")
    done

    if [[ ${#candidates[@]} -eq 0 ]]; then
        die "No USB serial device found. Is the MeshCore node connected?"
    fi

    if [[ ${#candidates[@]} -gt 1 ]]; then
        warn "Multiple serial ports found: ${candidates[*]}"
        warn "Using first: ${candidates[0]}. Set SERIAL_PORT in $CONFIG_FILE to override."
    fi

    SERIAL_PORT="${candidates[0]}"
    log "Detected serial port: $SERIAL_PORT"
}

# ---------------------------------------------------------------------------
# Get firmware version currently running on the node via serial CLI
# Returns version string (e.g. "1.14.0") or empty string on failure
# ---------------------------------------------------------------------------
get_device_version() {
    log "Querying device firmware version via serial..."

    # Send 'ver' command and capture response (5-second timeout)
    local response
    response=$(python3 - <<PYEOF 2>/dev/null
import serial, time, sys

port  = "${SERIAL_PORT}"
baud  = ${SERIAL_BAUD}
timeout = 5

try:
    with serial.Serial(port, baud, timeout=timeout) as s:
        time.sleep(1)          # let device settle
        s.reset_input_buffer()
        s.write(b"ver\r\n")
        time.sleep(1)
        raw = s.read(s.in_waiting or 512).decode("utf-8", errors="replace")
        print(raw)
except Exception as e:
    sys.exit(1)
PYEOF
    ) || true

    # Parse "v1.14.0" / "1.14.0" / "Version: 1.14.0" etc.
    local version
    version=$(echo "$response" | grep -oP '(?i)(?:version[:\s]+)?v?\K\d+\.\d+\.\d+' | head -1)
    echo "$version"
}

# ---------------------------------------------------------------------------
# Read last-known version from state file
# ---------------------------------------------------------------------------
get_stored_version() {
    if [[ -f "$STATE_FILE" ]]; then
        cat "$STATE_FILE"
    else
        echo ""
    fi
}

# ---------------------------------------------------------------------------
# Fetch latest release info from GitHub
# ---------------------------------------------------------------------------
get_latest_release() {
    log "Checking GitHub for latest MeshCore release..."
    local api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
    local json
    json=$(curl -sf --max-time 15 "$api_url") || die "Failed to reach GitHub API."
    echo "$json"
}

# ---------------------------------------------------------------------------
# Version comparison: returns 0 if $1 < $2 (i.e. newer version available)
# ---------------------------------------------------------------------------
version_lt() {
    # Returns 0 (true) when $1 is strictly less than $2
    [[ "$1" == "$2" ]] && return 1
    local lower
    lower=$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)
    [[ "$lower" == "$1" ]]
}

# ---------------------------------------------------------------------------
# Download firmware binary for the configured hardware variant
# ---------------------------------------------------------------------------
download_firmware() {
    local release_json="$1"
    local tag version download_url firmware_path

    tag=$(echo "$release_json" | jq -r '.tag_name')
    version="${tag#v}"

    log "Latest release tag: $tag"

    # Find the asset whose name contains the hardware variant
    download_url=$(echo "$release_json" | jq -r \
        --arg hw "$HARDWARE_VARIANT" \
        '.assets[] | select(.name | test($hw; "i")) | .browser_download_url' \
        | head -1)

    if [[ -z "$download_url" ]]; then
        # Fallback: look for a generic "repeater" combined binary
        download_url=$(echo "$release_json" | jq -r \
            '.assets[] | select(.name | test("repeater"; "i")) | .browser_download_url' \
            | head -1)
    fi

    if [[ -z "$download_url" ]]; then
        die "No firmware binary found for hardware variant '${HARDWARE_VARIANT}' in release $tag."
    fi

    local filename
    filename=$(basename "$download_url")
    firmware_path="${FIRMWARE_DIR}/${filename}"

    mkdir -p "$FIRMWARE_DIR"

    log "Downloading: $download_url"
    curl -sfL --max-time 120 -o "$firmware_path" "$download_url" \
        || die "Failed to download firmware."

    log "Firmware saved to: $firmware_path"
    echo "$firmware_path"
}

# ---------------------------------------------------------------------------
# Flash the firmware using esptool
# ---------------------------------------------------------------------------
flash_firmware() {
    local firmware_path="$1"

    log "Preparing to flash $firmware_path -> $SERIAL_PORT ..."

    # Put device into bootloader mode:
    # esptool can trigger this automatically via DTR/RTS on most ESP32 boards.
    # If your board requires manual boot mode entry, do so now.
    log "Flashing... (this may take 60-120 seconds)"

    "$ESPTOOL" \
        --port  "$SERIAL_PORT" \
        --baud  "$FLASH_BAUD"  \
        --before default_reset \
        --after  hard_reset    \
        write_flash            \
        --flash_mode dio       \
        --flash_freq 80m       \
        --flash_size detect    \
        "$FLASH_ADDRESS" "$firmware_path" \
        && log "Flash completed successfully." \
        || die "esptool flash failed."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    log "=========================================="
    log " MeshCore Firmware Updater starting"
    log "=========================================="

    # Validate required config
    if [[ -z "$HARDWARE_VARIANT" ]]; then
        die "HARDWARE_VARIANT is not set in $CONFIG_FILE. Cannot select firmware binary."
    fi

    check_deps
    wait_for_network
    detect_serial_port

    # 1. Query running firmware version
    local current_version
    current_version=$(get_device_version)
    if [[ -z "$current_version" ]]; then
        warn "Could not read version from device via serial. Falling back to stored version."
        current_version=$(get_stored_version)
    fi
    log "Current firmware version: ${current_version:-unknown}"

    # 2. Fetch latest release from GitHub
    local release_json latest_tag latest_version
    release_json=$(get_latest_release)
    latest_tag=$(echo "$release_json" | jq -r '.tag_name')
    latest_version="${latest_tag#v}"
    log "Latest available version: $latest_version"

    # 3. Compare versions
    if [[ -z "$current_version" ]]; then
        warn "Current version unknown – proceeding with update."
    elif ! version_lt "$current_version" "$latest_version"; then
        log "Firmware is already up to date ($current_version). Nothing to do."
        exit 0
    fi

    log "Newer firmware available: $current_version -> $latest_version"

    # 4. Download
    local firmware_path
    firmware_path=$(download_firmware "$release_json")

    # 5. Flash
    flash_firmware "$firmware_path"

    # 6. Persist new version
    mkdir -p "$(dirname "$STATE_FILE")"
    echo "$latest_version" > "$STATE_FILE"
    log "State file updated: $latest_version"

    log "Update complete. MeshCore node is running firmware $latest_version."
}

main "$@"
