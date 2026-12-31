#!/usr/bin/env bash
# ==============================================================================
# Script Name: backup_usb.sh (Log Managed, Space-Safe & Systemd Ready)
# Description: Production automated incremental backup script targeting external
#              USB storage media. Features UUID auto-mounting, filesystem-aware
#              rsync permission adaptation (exFAT/FAT32/NTFS/EXT4), space-safe
#              command-line source target selection, root/sudo privilege checks,
#              timestamped rotation (retaining current + 5 old backups), dual
#              console/file logging, process locking (flock), and 2,500-line log
#              file pruning with systemd journal reporting.
# Usage:       sudo ./backup_usb.sh "/path/to/source folder"
# ==============================================================================

set -euo pipefail

# Terminal ANSI Color Codes
LIGHT_BLUE='\033[94m'
NC='\033[0m'


# ------------------------------------------------------------------------------
# 0. PROCESS CONCURRENCY LOCKING (FLOCK)
# ------------------------------------------------------------------------------
LOCK_FILE="/var/lock/backup_usb.lock"
if [ "$EUID" -ne 0 ]; then
    LOCK_FILE="/tmp/backup_usb_${EUID}.lock"
fi

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "[NOTICE] $(date '+%Y-%m-%d %H:%M:%S') Another instance of backup_usb.sh is currently running. Exiting gracefully."
    exit 0
fi

# ------------------------------------------------------------------------------
# CONFIGURATION & DUAL-LOGGING SETUP
# ------------------------------------------------------------------------------
USB_DEVICE="/dev/sdb1"
USB_UUID="3CE5930F7B574958"                 # Specific drive UUID from blkid
DEFAULT_MOUNT="/mnt/usb_backup"            # Fallback headless mount target
RETENTION_COUNT=5                          # Retain current + 5 incremental rotations
LOG_FILE="/var/log/backup_usb.log"
MAX_LOG_LINES=2500                         # Maximum log line threshold
AUTO_MOUNTED=false

# Prepare log directory and establish dual logging (stdout/stderr + log file)
LOG_DIR="$(dirname "$LOG_FILE")"
mkdir -p "$LOG_DIR" 2>/dev/null || true

if touch "$LOG_FILE" 2>/dev/null; then
    exec > >(tee -a "$LOG_FILE") 2>&1
else
    echo "NOTICE: $LOG_FILE is not writable by current user. Logging to stdout/journal only."
fi

# ------------------------------------------------------------------------------
# 1. PARAMETER & ARGUMENT VALIDATION (SPACE-SAFE)
# ------------------------------------------------------------------------------
if [ "$#" -lt 1 ]; then
    echo "Error: Missing source directory parameter."
    echo "Usage: sudo $0 \"<source_directory_path>\""
    echo "Examples:"
    echo "  sudo $0 /etc"
    echo "  sudo $0 \"/home/user/My Documents\""
    echo "  sudo $0 /var/www"
    exit 1
fi

SRC_INPUT="$1"

if [ ! -d "$SRC_INPUT" ]; then
    echo "Error: Source directory '$SRC_INPUT' does not exist or is not a directory."
    exit 1
fi

SRC_DIR="$(cd "$SRC_INPUT" && pwd)"
FOLDER_NAME="$(basename "$SRC_DIR")"

if [ -z "$FOLDER_NAME" ] || [ "$FOLDER_NAME" = "/" ]; then
    FOLDER_NAME="root_system"
fi

# ------------------------------------------------------------------------------
# 2. PRIVILEGE & NON-INTERACTIVE TTY CHECKS
# ------------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
    echo "WARNING: Script is NOT running as root (EUID $EUID)."
    echo "Backing up system directories or files owned by root may fail or omit files."

    if [ -t 0 ]; then
        read -p "Do you want to continue without root permissions? (y/N): " -r CONFIRMATION
        if [[ ! "$CONFIRMATION" =~ ^[Yy]$ ]]; then
            echo "Aborted by user. Re-run with: sudo $0 \"$SRC_INPUT\""
            exit 1
        fi
    else
        echo "Non-interactive session detected (systemd/cron). Continuing with current EUID..."
    fi
fi

# ------------------------------------------------------------------------------
# 3. MOUNT VERIFICATION & DYNAMIC MOUNT DISCOVERY
# ------------------------------------------------------------------------------
USB_MOUNT=""

# A. Check if currently mounted via findmnt or /proc/mounts (Nemo / Desktop auto-mount)
if command -v findmnt &>/dev/null; then
    USB_MOUNT="$(findmnt -n -o TARGET "$USB_DEVICE" 2>/dev/null || findmnt -n -o TARGET UUID="$USB_UUID" 2>/dev/null || true)"
fi

if [ -z "$USB_MOUNT" ] && grep -q "$USB_UUID" /proc/mounts 2>/dev/null; then
    USB_MOUNT="$(grep "$USB_UUID" /proc/mounts | awk '{print $2}' | head -n1)"
fi

if [ -z "$USB_MOUNT" ] && grep -q "^$USB_DEVICE" /proc/mounts 2>/dev/null; then
    USB_MOUNT="$(grep "^$USB_DEVICE" /proc/mounts | awk '{print $2}' | head -n1)"
fi

# B. Headless auto-mount if unmounted
if [ -z "$USB_MOUNT" ]; then
    echo "USB drive is not currently mounted. Attempting background mount..."
    mkdir -p "$DEFAULT_MOUNT"

    if mount UUID="$USB_UUID" "$DEFAULT_MOUNT" 2>/dev/null; then
        USB_MOUNT="$DEFAULT_MOUNT"
        AUTO_MOUNTED=true
        echo "Successfully mounted USB drive (UUID=$USB_UUID) at $USB_MOUNT."
    elif [ -b "$USB_DEVICE" ] && mount "$USB_DEVICE" "$DEFAULT_MOUNT" 2>/dev/null; then
        USB_MOUNT="$DEFAULT_MOUNT"
        AUTO_MOUNTED=true
        echo "Successfully mounted USB device ($USB_DEVICE) at $USB_MOUNT."
    else
        echo "[NOTICE] External USB drive ($USB_DEVICE / UUID=$USB_UUID) is not connected or failed to mount."
        echo "Exiting gently. Will retry on next scheduled timer execution."
        exit 0
    fi
else
    echo "Verified: External USB drive is active at mountpoint: $USB_MOUNT"
    AUTO_MOUNTED=false
fi

# Strict safety assertion
if ! mountpoint -q "$USB_MOUNT"; then
    echo "CRITICAL ERROR: Destination '$USB_MOUNT' is not an active mountpoint. Aborting to protect root filesystem."
    exit 1
fi

echo "====================================================================="
echo " [$(date '+%Y-%m-%d %H:%M:%S')] Starting External USB Backup Job"
echo " Source Directory : $SRC_DIR"
echo " Target Folder ID : $FOLDER_NAME"
echo " USB Mount Target : $USB_MOUNT"
echo " Target USB UUID  : $USB_UUID"
echo "====================================================================="

# ------------------------------------------------------------------------------
# 4. FILESYSTEM TYPE DETECTION & RSYNC PERMISSION ADAPTATION
# ------------------------------------------------------------------------------
FS_TYPE=$(findmnt -n -o FSTYPE "$USB_MOUNT" 2>/dev/null || echo "unknown")
echo "Target USB Filesystem Type: ${FS_TYPE}"

# Default to standard archive mode (-a) for native Linux filesystems (ext4, btrfs, xfs)
RSYNC_PERM_FLAGS=("-a")

# Check for Windows/non-POSIX filesystems.
# Note: Linux mounts NTFS drives via FUSE (ntfs-3g), which reports as "fuseblk".
if [[ "$FS_TYPE" == "exfat" || "$FS_TYPE" == "vfat" || "$FS_TYPE" == "ntfs" || "$FS_TYPE" == "ntfs3" || "$FS_TYPE" == "fuseblk" || "$FS_TYPE" == "msdos" ]]; then
    echo "Non-POSIX filesystem detected ($FS_TYPE). Adapting rsync ownership/permission flags..."

    # Note: -rltD omits symlinks (-l) only if unsupported; keep -rtD --no-links or -rltD depending on need
    # -r: recursive, -l: copy symlinks, -t: preserve modification times, -D: preserve device/special files
    # --no-owner/--no-group/--no-perms: skip Linux UID/GID/chmod translations unsupported by NTFS
    # --modify-window=1: prevents false "file changed" re-copies caused by NTFS vs Linux timestamp rounding
    RSYNC_PERM_FLAGS=("-rltD" "--no-owner" "--no-group" "--no-perms" "--modify-window=1")
fi

# ------------------------------------------------------------------------------
# 5. DESTINATION PATH & ROTATION DIRECTORIES
# ------------------------------------------------------------------------------
DEST_BASE="${USB_MOUNT}/backups/${FOLDER_NAME}"
CURRENT_DIR="${DEST_BASE}/current"
TIMESTAMP="$(date +%Y-%m-%d_%H-%M-%S)"
ROTATE_DIR="${DEST_BASE}/rotate/${TIMESTAMP}"

mkdir -p "$CURRENT_DIR"
mkdir -p "${DEST_BASE}/rotate"

echo "Backup Destination : $DEST_BASE"
echo "Active Sync Target : $CURRENT_DIR"
echo "Incremental Rotation: $ROTATE_DIR"

# ------------------------------------------------------------------------------
# 6. RSYNC EXECUTION WITH INCREMENTAL ROTATION & EXIT CODE HANDLING
# ------------------------------------------------------------------------------
echo "-----------------------------------------------------------------"
echo " Executing rsync synchronization..."
echo "-----------------------------------------------------------------"
echo "Executing rsync synchronization..."
RSYNC_CMD=(
    rsync "${RSYNC_PERM_FLAGS[@]}" -v -h
    --delete
    --backup
    --backup-dir="$ROTATE_DIR"
    --exclude=".cache"
    --exclude="tmp"
    --exclude="lost+found"
    --exclude=".~lock.*"
    --exclude="*.swp"
    --exclude="*.tmp"
    # Exclude filenames with characters forbidden on exFAT / FAT32 / NTFS:
    --exclude=$'*\n*'
    --exclude=$'*\r*'
    --exclude='*:*'
    --exclude='*\**'
    --exclude='*\?*'
    --exclude='*"*'
    --exclude='*<*'
    --exclude='*>*'
    --exclude='*|*'
    --exclude=$'*\033*'
    # Exclude trailing spaces and trailing dots (also forbidden on Windows/NTFS/exFAT):
    --exclude='* '
    --exclude='*.'
    "$SRC_DIR/"
    "$CURRENT_DIR/"
)

set +e
"${RSYNC_CMD[@]}"
SYNC_EXIT=$?
set -e

if [ $SYNC_EXIT -eq 0 ]; then
    echo "rsync synchronization completed successfully."
elif [ $SYNC_EXIT -eq 24 ]; then
    echo "[WARNING] rsync finished with exit code 24 (some files changed or vanished during transfer)."
    echo "Sync considered successful for active files."
elif [ $SYNC_EXIT -eq 23 ]; then
    echo "=================================================================================================="
    echo " [ERROR] [$(date '+%Y-%m-%d %H:%M:%S')] USB Backup partial transfer (rsync exit code: 23)."
    echo " Possible Cause: Unsupported filename characters/symlinks on exFAT/NTFS, or permission error."
    echo " Check /var/log/backup_usb.log for the specific file that failed."
    echo "=================================================================================================="

    sync
    if [ "${AUTO_MOUNTED}" = true ]; then
        umount "$USB_MOUNT" 2>/dev/null || true;
    fi

exit 1
fi

# ------------------------------------------------------------------------------
# 7. ROTATION CLEANUP (RETAIN CURRENT + 5 OLD ROTATIONS)
# ------------------------------------------------------------------------------
if [ -d "$ROTATE_DIR" ] && [ -z "$(ls -A "$ROTATE_DIR")" ]; then
    rmdir "$ROTATE_DIR"
    echo "No files modified during sync; empty rotation directory removed."
fi

ROTATION_COUNT="$(find "${DEST_BASE}/rotate" -mindepth 1 -maxdepth 1 -type d | wc -l)"
if [ "$ROTATION_COUNT" -gt "$RETENTION_COUNT" ]; then
    EXCESS=$((ROTATION_COUNT - RETENTION_COUNT))
    echo "Cleaning up $EXCESS older backup rotation(s) (retaining current + $RETENTION_COUNT old)..."

    find "${DEST_BASE}/rotate" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z | head -z -n "$EXCESS" | while IFS= read -r -d '' OLD_ROT; do
        echo "Removing expired rotation: $OLD_ROT"
        rm -rf "$OLD_ROT"
    done
fi

# ------------------------------------------------------------------------------
# 8. BUFFER FLUSH & SAFE UNMOUNT
# ------------------------------------------------------------------------------
echo "Flushing file system write buffers (sync)..."
sync

if [ "${AUTO_MOUNTED}" = true ]; then
    echo "Unmounting USB drive at ${USB_MOUNT}..."
    umount "$USB_MOUNT"
    echo "USB drive safely unmounted."
fi

# ------------------------------------------------------------------------------
# 9. LOG FILE MAINTENANCE & TRUNCATION (MAX 2500 LINES)
# ------------------------------------------------------------------------------
if [ -f "$LOG_FILE" ] && [ -w "$LOG_FILE" ]; then
    LINE_COUNT="$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
    if [ "$LINE_COUNT" -gt "$MAX_LOG_LINES" ]; then
        TRUNCATED_LINES=$((LINE_COUNT - MAX_LOG_LINES))
        echo "[LOG_TRUNCATION] Log file $LOG_FILE ($LINE_COUNT lines) exceeds $MAX_LOG_LINES line limit. Pruning $TRUNCATED_LINES oldest lines..."
        TMP_LOG="$(mktemp)"
        tail -n "$MAX_LOG_LINES" "$LOG_FILE" > "$TMP_LOG"
        cp "$TMP_LOG" "$LOG_FILE"
        rm -f "$TMP_LOG"
    fi
fi

echo "======================================================================"
echo " [$(date '+%Y-%m-%d %H:%M:%S')] USB Backup Job Completed Successfully!"
echo " Backup Location: $DEST_BASE"
echo "======================================================================"
echo -e "${LIGHT_BLUE}############################################################################${NC}"
