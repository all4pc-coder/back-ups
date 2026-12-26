#!/usr/bin/env bash
# ================================================================================
# Script Name: deploy_backups.sh
# Description: Production deployment script for Linux backup scripts and systemd
#              timers. Automatically resolves its own directory so it can be
#              invoked from anywhere, validates script syntax before deploying,
#              and installs all required files:
#              - backup_mmc.sh
#              - backup_usb.sh
#              - backup-mmc.service
#              - backup-mmc.timer
#              - backup-usb.service
#              - backup-usb.timer
# Usage:       sudo ./deploy_backups.sh  (or sudo /full/path/to/deploy_backups.sh)
# ================================================================================

set -euo pipefail

# Color palette for terminal output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

echo -e "${BLUE}=================================================================${NC}"
echo -e "${BLUE} Linux Backup & Systemd Timer Automated Installer${NC}"
echo -e "${BLUE}=================================================================${NC}"

# 1. Verify Root Privileges
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}ERROR: Root privileges required for system deployment.${NC}"
    echo -e "Please re-run this deployment script with sudo:"
    echo -e "  ${YELLOW}sudo $0${NC}"
    exit 1
fi

# Resolve the directory where deploy_backups.sh is located and switch to it
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
echo -e "Working directory: ${BLUE}$SCRIPT_DIR${NC}"

# 2. Define Required Artifacts
REQUIRED_FILES=(
    "backup_mmc.sh"
    "backup_usb.sh"
    "backup-mmc.service"
    "backup-mmc.timer"
    "backup-usb.service"
    "backup-usb.timer"
)

# 3. Verify All Files Exist & Validate Bash Syntax
echo -e "\n${YELLOW}[1/5] Verifying required deployment files & script syntax...${NC}"
MISSING_COUNT=0
for FILE in "${REQUIRED_FILES[@]}"; do
    if [ -f "$FILE" ]; then
        echo -e "  [✓] Found: ${GREEN}$FILE${NC}"
    else
        echo -e "  [✗] MISSING: ${RED}$FILE${NC}"
        MISSING_COUNT=$((MISSING_COUNT + 1))
    fi
done

if [ "$MISSING_COUNT" -gt 0 ]; then
    echo -e "\n${RED}CRITICAL ERROR: $MISSING_COUNT required file(s) missing from $SCRIPT_DIR.${NC}"
    echo -e "Please ensure all scripts and systemd unit files are in the same folder and re-run."
    exit 1
fi

# Check Bash syntax before copying anything to /usr/local/bin/
for SCRIPT in "backup_mmc.sh" "backup_usb.sh"; do
    if bash -n "$SCRIPT" && { ! command -v shellcheck >/dev/null 2>&1 || shellcheck "$SCRIPT"; }; then
        echo -e "  [✓] Syntax & Lint OK: ${GREEN}$SCRIPT${NC}"
    else
        echo -e "  [✗] SYNTAX/LINT ERROR in ${RED}$SCRIPT${NC} — deployment aborted!"
        exit 1
    fi
done

# 4. Install executables to /usr/local/bin/ with root:root ownership and 0755 permissions
echo -e "\n${YELLOW}[2/5] Installing backup scripts to /usr/local/bin/...${NC}"
install -o root -g root -m 0755 backup_mmc.sh /usr/local/bin/backup_mmc.sh
install -o root -g root -m 0755 backup_usb.sh /usr/local/bin/backup_usb.sh

echo -e "  [✓] /usr/local/bin/backup_mmc.sh ${GREEN}(Executable)${NC}"
echo -e "  [✓] /usr/local/bin/backup_usb.sh ${GREEN}(Executable)${NC}"

# 5. Install systemd unit files to /etc/systemd/system/ with root:root ownership and 0644 permissions
echo -e "\n${YELLOW}[3/5] Installing systemd service and timer unit files...${NC}"
TARGET_USER="${SUDO_USER:-$USER}"

for SVC in "backup-mmc.service" "backup-usb.service"; do
    TMP_SVC="$(mktemp)"
    sed "s|/home/YOUR_USER|/home/${TARGET_USER}|g" "$SVC" > "$TMP_SVC"
    install -o root -g root -m 0644 "$TMP_SVC" "/etc/systemd/system/$SVC"
    rm -f "$TMP_SVC"
    echo -e "  [✓] /etc/systemd/system/$SVC ${GREEN}(User: $TARGET_USER)${NC}"
done

install -o root -g root -m 0644 backup-mmc.timer /etc/systemd/system/backup-mmc.timer
install -o root -g root -m 0644 backup-usb.timer /etc/systemd/system/backup-usb.timer
echo -e "  [✓] /etc/systemd/system/backup-mmc.timer"
echo -e "  [✓] /etc/systemd/system/backup-usb.timer"

# 6. Reload Systemd Daemon & Enable Timers
echo -e "\n${YELLOW}[4/5] Reloading systemd daemon & enabling daily timer schedules...${NC}"
systemctl daemon-reload
systemd-analyze verify /etc/systemd/system/backup-mmc.service /etc/systemd/system/backup-mmc.timer \
    /etc/systemd/system/backup-usb.service /etc/systemd/system/backup-usb.timer || true

systemctl enable --now backup-mmc.timer
systemctl enable --now backup-usb.timer

echo -e "  [✓] backup-mmc.timer ${GREEN}(Active & Enabled)${NC}"
echo -e "  [✓] backup-usb.timer ${GREEN}(Active & Enabled)${NC}"

# 7. Verify Schedule & Provide Usage Summary
echo -e "\n${YELLOW}[5/5] Deployment Verification & Status Summary:${NC}"
echo -e "${BLUE}-----------------------------------------------------------------${NC}"

if command -v systemctl &>/dev/null; then
    systemctl list-timers --all | grep -E 'backup-mmc|backup-usb' || true
fi

echo -e "${BLUE}=================================================================${NC}"
echo -e "${GREEN} SUCCESS: Linux Backup System Successfully Deployed!${NC}"
echo -e "${BLUE}=================================================================${NC}"
echo -e "Useful management & monitoring commands:"
echo -e "  • Check active timers  : ${YELLOW}sudo systemctl list-timers | grep -E 'backup-mmc|backup-usb'${NC}"
echo -e "  • Run manual test job  : ${YELLOW}sudo systemctl start backup-mmc.service backup-usb.service${NC}"
echo -e "  • Inspect MMC logs     : ${YELLOW}sudo journalctl -u backup-mmc.service -e --no-pager${NC}"
echo -e "  • Inspect USB logs     : ${YELLOW}sudo journalctl -u backup-usb.service -e --no-pager${NC}"
echo -e "  • View log file sizes  : ${YELLOW}wc -l /var/log/backup_mmc.log /var/log/backup_usb.log${NC}"
echo -e "${BLUE}=================================================================${NC}"
