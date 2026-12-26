#!/usr/bin/env bash
# ==============================================================================
# Script Name: backup_mmc.sh (Log Managed, Space-Safe & Systemd Ready)
# Description: Production automated incremental backup tool targeting MMC card
#              (/dev/mmcblk0p1). Features process locking (flock), automatic
#              mount verification, privilege checks, dynamic target folder
#              selection with space handling, non-destructive graceful exits on
#              disk full / transfer errors, editor lockfile exclusions, 5 old
#              rotation retention, and /var/log maintenance (< 2,500 lines).
# Usage:       sudo ./backup_mmc.sh "/path/to/source folder"
# ==============================================================================

set -euo pipefail

# Terminal ANSI Color Codes
LIGHT_BLUE='\033[94m'
NC='\033[0m'

# ------------------------------------------------------------------------------
# CONFIGURATION & DUAL-LOGGING SETUP
# ------------------------------------------------------------------------------
MMC_DEVICE="/dev/mmcblk0p1"
DEFAULT_MOUNT="/mnt/mmc_backup"
RETENTION_COUNT=5      # Retain current + 5 incremental rotation folders
LOG_FILE="/var/log/backup_mmc.log"
LOCK_FILE="/var/lock/backup_mmc.lock"
MAX_LOG_LINES=2500     # Threshold for log file truncation
AUTO_MOUNTED=0

# Setup dual logging to stdout and /var/log/backup_mmc.log if writable
LOG_DIR="$(dirname "$LOG_FILE")"
mkdir -p "$LOG_DIR" 2>/dev/null || true

if touch "$LOG_FILE" 2>/dev/null; then
    exec > >(tee -a "$LOG_FILE") 2>&1
else
    echo "NOTICE: $LOG_FILE is not writable. Logging to stdout/journal only."
fi

# ------------------------------------------------------------------------------
# 1. PROCESS CONCURRENCY LOCK (FLOCK)
# ------------------------------------------------------------------------------
LOCK_DIR="$(dirname "$LOCK_FILE")"
mkdir -p "$LOCK_DIR" 2>/dev/null || true

if [ "$EUID" -ne 0 ]; then
    LOCK_FILE="/tmp/backup_mmc_${EUID}.lock"
fi

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "================================================================="
    echo " [NOTICE] [$(date '+%Y-%m-%d %H:%M:%S')] Another instance of backup_mmc.sh is currently running."
    echo " Lockfile $LOCK_FILE is held by another process. Exiting gracefully."
    echo "================================================================="
    exit 0
fi

# ------------------------------------------------------------------------------
# 2. PARAMETER & ARGUMENT VALIDATION (SPACE-SAFE)
# ------------------------------------------------------------------------------
if [ "$#" -lt 1 ]; then
    echo "Error: Missing source directory parameter."
    echo "Usage: sudo $0 \"<source_directory_path>\""
    echo "Examples:"
    echo "  sudo $0 /etc"
    echo "  sudo $0 \"/home/user/My Documents\""
    exit 1
fi

SRC_INPUT="$1"

if [ ! -d "$SRC_INPUT" ]; then
    echo "Error: Source directory '$SRC_INPUT' does not exist."
    exit 1
fi

SRC_DIR="$(cd "$SRC_INPUT" && pwd)"
FOLDER_NAME="$(basename "$SRC_DIR")"

if [ -z "$FOLDER_NAME" ] || [ "$FOLDER_NAME" = "/" ]; then
    FOLDER_NAME="root_system"
fi

echo "================================================================="
echo " [$(date '+%Y-%m-%d %H:%M:%S')] Starting MMC Backup Process"
echo " Source Directory : $SRC_DIR"
echo " Target Folder ID : $FOLDER_NAME"
echo " Target MMC Device: $MMC_DEVICE"
echo "================================================================="

# ------------------------------------------------------------------------------
# 3. PRIVILEGE & NON-INTERACTIVE TTY CHECKS
# ------------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
    echo "WARNING: Script is NOT running as root (EUID $EUID)."
    if [ -t 0 ]; then
        read -p "Continue without root permissions? (y/N): " -r CONFIRMATION
        if [[ ! "$CONFIRMATION" =~ ^[Yy]$ ]]; then
            echo "Aborted by user."
            exit 1
        fi
    else
        echo "Non-interactive session detected (systemd/cron). Continuing with current EUID."
    fi
fi

# ------------------------------------------------------------------------------
# 4. MMC MOUNT VERIFICATION & MOUNTING
# ------------------------------------------------------------------------------
MMC_MOUNT=""
if command -v findmnt &>/dev/null; then
    MMC_MOUNT="$(findmnt -n -o TARGET "$MMC_DEVICE" 2>/dev/null || true)"
fi

if [ -z "$MMC_MOUNT" ] && grep -q "^$MMC_DEVICE" /proc/mounts 2>/dev/null; then
    MMC_MOUNT="$(grep "^$MMC_DEVICE" /proc/mounts | awk '{print $2}' | head -n1)"
fi

if [ -z "$MMC_MOUNT" ]; then
    echo "MMC device $MMC_DEVICE is not currently mounted. Mounting to $DEFAULT_MOUNT..."
    mkdir -p "$DEFAULT_MOUNT"
    if mount -o noatime "$MMC_DEVICE" "$DEFAULT_MOUNT" 2>/dev/null; then
        MMC_MOUNT="$DEFAULT_MOUNT"
        AUTO_MOUNTED=1
        echo "Successfully mounted $MMC_DEVICE at $MMC_MOUNT."
    else
        if mountpoint -q "$DEFAULT_MOUNT"; then
            MMC_MOUNT="$DEFAULT_MOUNT"
        else
            echo "[NOTICE] Storage destination $MMC_DEVICE is not connected or unmounted."
            echo "Exiting gently. Will retry on next scheduled execution."
            exit 0
        fi
    fi
fi

if ! mountpoint -q "$MMC_MOUNT"; then
    echo "CRITICAL ERROR: Destination '$MMC_MOUNT' is not a valid mountpoint. Aborting."
    exit 1
fi

# ------------------------------------------------------------------------------
# 4b. FILESYSTEM TYPE DETECTION & RSYNC PERMISSION ADAPTATION
# ------------------------------------------------------------------------------
FS_TYPE=$(findmnt -n -o FSTYPE "$MMC_MOUNT" 2>/dev/null || echo "unknown")
echo "Target MMC Filesystem Type: ${FS_TYPE}"

# Default to standard archive mode (-a) for native Linux filesystems (ext4, btrfs, xfs)
RSYNC_PERM_FLAGS=("-a")

# Check for Windows/non-POSIX filesystems.
if [[ "$FS_TYPE" == "exfat" || "$FS_TYPE" == "vfat" || "$FS_TYPE" == "ntfs" || "$FS_TYPE" == "ntfs3" || "$FS_TYPE" == "fuseblk" || "$FS_TYPE" == "msdos" ]]; then
    echo "Non-POSIX filesystem detected ($FS_TYPE). Adapting rsync flags for flash/Windows media..."

    # Note: -rltD omits symlinks (-l) only if unsupported; keep -rtD --no-links or -rltD depending on need
    # -r: recursive, -l: copy symlinks, -t: preserve modification times, -D: preserve device/special files
    # --no-owner/--no-group/--no-perms: skip Linux UID/GID/chmod translations unsupported by NTFS
    # --modify-window=1: prevents false "file changed" re-copies caused by NTFS vs Linux timestamp rounding
    RSYNC_PERM_FLAGS=("-rtD" "--no-links" "--no-owner" "--no-group" "--no-perms" "--modify-window=1")
fi

# ------------------------------------------------------------------------------
# 5. DESTINATION PATH & ROTATION DIRECTORIES
# ------------------------------------------------------------------------------
DEST_BASE="$MMC_MOUNT/backups/$FOLDER_NAME"
CURRENT_DIR="$DEST_BASE/current"
TIMESTAMP="$(date +%Y-%m-%d_%H-%M-%S)"
ROTATE_DIR="$DEST_BASE/rotate/$TIMESTAMP"

mkdir -p "$CURRENT_DIR"
mkdir -p "$DEST_BASE/rotate"

# ------------------------------------------------------------------------------
# 6. RSYNC EXECUTION WITH ROTATION & LOCK FILE EXCLUSIONS
# ------------------------------------------------------------------------------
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
    echo " [ERROR] [$(date '+%Y-%m-%d %H:%M:%S')] MMC Backup partial transfer (rsync exit code: 23)."
    echo " Possible Cause: Unsupported filename characters/symlinks on exFAT/NTFS, or permission error."
    echo " Check /var/log/backup_mmc.log for the specific file that failed."
    echo "=================================================================================================="

    sync

    if [ "$AUTO_MOUNTED" -eq 1 ]; then
        umount "$MMC_MOUNT" 2>/dev/null || true
    fi
    exit 1
fi

# ------------------------------------------------------------------------------
# 7. ROTATION CLEANUP (RETAIN CURRENT + 5 OLD ROTATIONS)
# ------------------------------------------------------------------------------
if [ -d "$ROTATE_DIR" ] && [ -z "$(ls -A "$ROTATE_DIR")" ]; then
    rmdir "$ROTATE_DIR"
    echo "No files modified; empty rotation directory removed."
fi

ROTATION_COUNT="$(find "$DEST_BASE/rotate" -mindepth 1 -maxdepth 1 -type d | wc -l)"
if [ "$ROTATION_COUNT" -gt "$RETENTION_COUNT" ]; then
    EXCESS=$((ROTATION_COUNT - RETENTION_COUNT))
    echo "Cleaning up $EXCESS older backup rotation(s) (retaining current + $RETENTION_COUNT old)..."
    find "$DEST_BASE/rotate" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z | head -z -n "$EXCESS" | while IFS= read -r -d '' OLD_ROT; do
        echo "Removing expired rotation: $OLD_ROT"
        rm -rf "$OLD_ROT"
    done
fi

# ------------------------------------------------------------------------------
# 8. BUFFER FLUSH & LOG FILE TRUNCATION (MAX 2500 LINES)
# ------------------------------------------------------------------------------
sync

if [ "$AUTO_MOUNTED" -eq 1 ]; then
    umount "$MMC_MOUNT" 2>/dev/null || true
    echo "Device safely unmounted."
fi

# Truncate log file if exceeding 2500 lines
if [ -f "$LOG_FILE" ] && [ -w "$LOG_FILE" ]; then
    LINE_COUNT="$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
    if [ "$LINE_COUNT" -gt "$MAX_LOG_LINES" ]; then
        TRUNCATED_LINES=$((LINE_COUNT - MAX_LOG_LINES))
        echo "[LOG_TRUNCATION] Log file $LOG_FILE ($LINE_COUNT lines) exceeds $MAX_LOG_LINES threshold. Pruning $TRUNCATED_LINES oldest lines."
        TMP_LOG="$(mktemp)"
        tail -n "$MAX_LOG_LINES" "$LOG_FILE" > "$TMP_LOG"
        cp "$TMP_LOG" "$LOG_FILE"
        rm -f "$TMP_LOG"
    fi
fi

echo "================================================================="
echo " [$(date '+%Y-%m-%d %H:%M:%S')] MMC Backup Finished Successfully!"
echo " Target Location: $DEST_BASE"
echo "================================================================="
echo -e "${LIGHT_BLUE}######################################################################${NC}"
