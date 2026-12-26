# Automated Linux Incremental Backup System (`systemd` + `rsync`) [![ShellCheck Lint](https://github.com/all4pc-coder/Mint-post-install/actions/workflows/lint.yml/badge.svg)](https://github.com/all4pc-coder/Mint-post-install/actions/workflows/lint.yml)

A lightweight, self-contained incremental backup solution for Linux desktops and laptops using `rsync` and `systemd` timers. Designed to automatically back up local directories to both an internal/external **SD/MMC card** and an **external USB hard drive** with timestamped version history, automatic drive detection, cross-platform filesystem adaptation, and self-pruning logs.

---

## Features

- **Standalone & Reusable CLI Design:** Accepts any source directory path as a space-safe argument (`$1`), allowing the same script to run ad-hoc from the terminal or power multiple `systemd` backup services without duplicating code.
- **Dual Storage Targets:** Independent backup pipelines for an MMC/SD card (`backup_mmc.sh`) and an external USB drive (`backup_usb.sh`).
- **Incremental Rotation Retention:** Maintains a live mirror (`current/`) alongside the last **5** timestamped incremental snapshots (`rotate/YYYY-MM-DD_HH-MM-SS/`) of modified or deleted files.
- **Smart Mount & Filesystem Handling:**
  - Automatically detects desktop auto-mounts (`/media/...`) or performs a headless fallback mount (`/mnt/...`) with `-o noatime` to minimize flash write wear on SD/MMC media.
  - Adapts `rsync` permission, symlink, and timestamp flags automatically (`--no-owner --no-group --no-perms --modify-window=1`, plus `--no-links` on MMC) in **both** `backup_mmc.sh` and `backup_usb.sh` when writing to non-POSIX filesystems (`NTFS`, `exFAT`, `FAT32`), while using full archive mode (`-a`) on native Linux filesystems (`ext4`, `btrfs`, `xfs`).
  - Exits gracefully without failing if the target drive is unplugged.
- **Cross-Platform Filename Exclusions:** Automatically excludes files and directories containing characters forbidden on Windows/exFAT/NTFS (`\n`, `\r`, `:`, `*`, `?`, `"`, `<`, `>`, `|`, trailing spaces, and trailing dots) so non-standard Linux filenames never abort a scheduled backup.
- **Concurrency & Privilege Safety Guards:**
  - Uses `flock` process locking to prevent overlapping runs, automatically scoping lockfiles to `/tmp/backup_*_${EUID}.lock` during non-root manual runs so `fs.protected_regular` never blocks `root` or `systemd`.
  - Validates mountpoints before writing to protect the root filesystem.
- **Self-Maintaining Logs:** Writes dual output to `systemd` journal and `/var/log/backup_*.log`, automatically pruning the oldest entries in-place once a log exceeds **2,500 lines**.
- **Catch-Up Scheduling (`Persistent=true`):** If the computer was powered off during the scheduled backup window, `systemd` automatically runs the missed backup shortly after the next boot.

---

## Repository Structure

    .
    ├── backup_mmc.sh           # Incremental backup script for MMC/SD card (/dev/mmcblk0p1)
    ├── backup_usb.sh           # Incremental backup script for external USB drive (by UUID)
    ├── backup-mmc.service      # Systemd oneshot service unit for MMC backup
    ├── backup-mmc.timer        # Systemd daily schedule timer for MMC backup
    ├── backup-usb.service      # Systemd oneshot service unit for USB backup
    ├── backup-usb.timer        # Systemd daily schedule timer for USB backup
    ├── deploy_backups.sh       # Atomic installer with syntax/lint checks & timer setup
    └── README.md               # Project documentation

---

## Backup Directory Layout

On each target drive, backups are organized dynamically by the name of the source folder passed as an argument (for example, backing up `/home/daniel/work` creates `backups/work/`):

    <MOUNT_POINT>/backups/work/
    ├── current/                        # Latest exact mirror of the source directory
    └── rotate/                         # Previous versions of changed/deleted files (max 5 kept)
        ├── 2026-11-30_21-20-00/
        ├── 2026-12-01_21-20-00/
        └── 2026-12-02_21-20-00/

---

## Configuration Before Deploying

Before running the installer on a new machine, review and adjust the target identifiers to match your hardware and directories:

1. **Drive Identifiers:**
   - In `backup_mmc.sh`: Set `MMC_DEVICE` (default: `/dev/mmcblk0p1`).
   - In `backup_usb.sh`: Set `USB_DEVICE` and `USB_UUID` (find your drive's UUID with `lsblk -f` or `sudo blkid`).
2. **Source Directory:**
   - In `backup-mmc.service` and `backup-usb.service`: Update the path passed to `ExecStart` (e.g., `ExecStart=/usr/local/bin/backup_usb.sh "/home/daniel/work"`).
3. **Schedule Times (Optional):**
   - In `backup-mmc.timer` and `backup-usb.timer`: Adjust `OnCalendar=` as needed (staggered by a few minutes from `:00` to avoid overlapping with hourly `cron` jobs like Timeshift).

---

## Installation & Deployment

Run the automated deployment script from anywhere on your system:

    chmod +x deploy_backups.sh
    sudo ./deploy_backups.sh

The installer automatically:
1. Verifies all required scripts and unit files are present.
2. Validates Bash syntax (`bash -n`) and runs `shellcheck` (if installed) on both backup scripts.
3. Installs executables atomically to `/usr/local/bin/` (`root:root`, mode `0755`).
4. Installs `.service` and `.timer` units to `/etc/systemd/system/` (`root:root`, mode `0644`).
5. Reloads `systemd`, verifies unit syntax (`systemd-analyze verify`), and enables both daily timers immediately.

---

## Standalone CLI Usage

Both scripts work completely standalone without `systemd` and accept any target directory path (including paths with spaces) as an argument:

    sudo /usr/local/bin/backup_mmc.sh "/path/to/My Documents"
    sudo /usr/local/bin/backup_usb.sh "/etc"

---

## Everyday `systemd` Management & Monitoring

### Check Active Timer Schedules
    sudo systemctl list-timers | grep -E 'backup-mmc|backup-usb'

### Trigger a Manual Backup Run via `systemd`
    sudo systemctl start backup-mmc.service
    sudo systemctl start backup-usb.service

### Inspect Logs (`journalctl` or Log Files)
    # View recent systemd journal entries
    sudo journalctl -u backup-mmc.service -e --no-pager
    sudo journalctl -u backup-usb.service -e --no-pager

    # Check persistent log files and line counts
    wc -l /var/log/backup_mmc.log /var/log/backup_usb.log
    tail -n 50 /var/log/backup_usb.log

---

## Troubleshooting

- **Backup skipped with `[NOTICE] ... not connected or unmounted`:** Expected behavior when the MMC card or USB drive is unplugged; the script exits cleanly (`status=0`) and retries on the next scheduled run.
- **`rsync` exit code `24` warning:** Occurs when a temporary or open editor file vanishes mid-transfer; handled gracefully as a non-fatal warning.
- **`rsync` exit code `23` (`Invalid argument (22)`):** Occurs when transferring files with characters or attributes unsupported by `exFAT`/`FAT32`/`NTFS` (such as `\n`, `:`, `?`, `*`, symlinks, or trailing spaces). Both scripts automatically exclude standard Windows-forbidden characters, and `backup_mmc.sh` logs a specific diagnostic notice if another unsupported attribute is encountered.
- **Non-root manual runs:** Running without `sudo` automatically uses `/tmp/backup_*_${EUID}.lock` so `/var/lock` remains owned by `root` for scheduled `systemd` executions.
