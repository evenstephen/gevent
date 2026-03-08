#!/usr/bin/env bash
# =============================================================================
# install.sh
# One-shot installer for the MeshCore firmware auto-updater on Raspberry Pi OS.
# Run as root:  sudo bash install.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}[OK]${NC}  $*"; }
info() { echo -e "${YELLOW}[--]${NC}  $*"; }
fail() { echo -e "${RED}[ERR]${NC} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || fail "Please run as root: sudo bash install.sh"

# ---------------------------------------------------------------------------
# 1. System dependencies
# ---------------------------------------------------------------------------
info "Installing system dependencies..."
apt-get update -qq
apt-get install -y --no-install-recommends \
    curl jq python3 python3-pip python3-serial
ok "System packages installed."

# esptool
if ! command -v esptool.py &>/dev/null; then
    info "Installing esptool..."
    pip3 install --break-system-packages esptool 2>/dev/null \
        || pip3 install esptool
    ok "esptool installed."
else
    ok "esptool already present: $(esptool.py version 2>&1 | head -1)"
fi

# ---------------------------------------------------------------------------
# 2. Install the updater script
# ---------------------------------------------------------------------------
info "Installing updater script to /usr/local/bin/meshcore-update.sh ..."
install -m 0755 "${SCRIPT_DIR}/meshcore-update.sh" /usr/local/bin/meshcore-update.sh
ok "Script installed."

# ---------------------------------------------------------------------------
# 3. Config directory & example config
# ---------------------------------------------------------------------------
mkdir -p /etc/meshcore-updater
if [[ ! -f /etc/meshcore-updater/config ]]; then
    install -m 0640 "${SCRIPT_DIR}/config.example" /etc/meshcore-updater/config
    echo
    echo -e "${YELLOW}*** ACTION REQUIRED ***${NC}"
    echo "Edit /etc/meshcore-updater/config and set HARDWARE_VARIANT"
    echo "to match your MeshCore node's hardware, then re-enable the service."
    echo
else
    ok "Config already exists at /etc/meshcore-updater/config – not overwriting."
fi

# ---------------------------------------------------------------------------
# 4. State and firmware directories
# ---------------------------------------------------------------------------
mkdir -p /var/lib/meshcore-updater/firmware
ok "State directories created."

# ---------------------------------------------------------------------------
# 5. Systemd service
# ---------------------------------------------------------------------------
info "Installing systemd service..."
install -m 0644 "${SCRIPT_DIR}/meshcore-update.service" \
    /etc/systemd/system/meshcore-update.service
systemctl daemon-reload
systemctl enable meshcore-update.service
ok "Service enabled (meshcore-update.service)."

# ---------------------------------------------------------------------------
# 6. Ensure systemd-networkd-wait-online is enabled (needed by the service)
# ---------------------------------------------------------------------------
if systemctl list-unit-files systemd-networkd-wait-online.service &>/dev/null; then
    systemctl enable systemd-networkd-wait-online.service 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo
echo -e "${GREEN}Installation complete.${NC}"
echo
echo "Next steps:"
echo "  1. Edit /etc/meshcore-updater/config – set HARDWARE_VARIANT (and"
echo "     optionally SERIAL_PORT) for your hardware."
echo "  2. Connect your MeshCore node via USB."
echo "  3. Reboot, or run the updater manually:"
echo "       sudo systemctl start meshcore-update.service"
echo "  4. Check logs:"
echo "       sudo journalctl -u meshcore-update.service -f"
echo "       sudo tail -f /var/log/meshcore-updater.log"
