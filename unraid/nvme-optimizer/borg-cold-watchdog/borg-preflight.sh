#!/bin/bash
###############################################################################
# borg-preflight.sh — Pre-backup gate for Borg
#
# Called before each Borg backup. Verifies pool is healthy and writable,
# creates a backup lock so the watchdog won't modify the pool mid-backup.
#
# Exit 0 = proceed with backup
# Exit 1 = skip backup (pool unhealthy)
###############################################################################

RUN_DIR="/var/run/borg-cold"
LOCK_FILE="${RUN_DIR}/backup.lock"
POOL_MOUNT="/mnt/disks/borg-cold"
ARCHIVE_PATH="${POOL_MOUNT}/CarthageNAS_BorgArchive"

# Clean up lock on exit (success or failure)
cleanup() {
    rm -f "$LOCK_FILE"
}
trap cleanup EXIT

# Check pool status
STATUS=$(cat "${RUN_DIR}/pool.status" 2>/dev/null)
if [ -z "$STATUS" ]; then
    echo "ERROR: Watchdog not running (no pool status file)"
    /usr/local/emhttp/webGui/scripts/notify \
        -e "borg-cold" -s "Borg Backup" \
        -d "Backup skipped: watchdog not running" -i "warning" 2>/dev/null
    exit 1
fi

# Only run backup if HDD is available (that's where the archive lives)
case "$STATUS" in
    FULL|DEGRADED_HDD_ONLY)
        echo "Pool status: $STATUS — proceeding with backup"
        ;;
    DEGRADED_T5_ONLY)
        echo "Pool status: $STATUS — archive on HDD which is offline, skipping"
        /usr/local/emhttp/webGui/scripts/notify \
            -e "borg-cold" -s "Borg Backup" \
            -d "Backup skipped: HDD offline (pool T5-only)" -i "warning" 2>/dev/null
        exit 1
        ;;
    DOWN)
        echo "Pool status: DOWN — no drives available, skipping"
        /usr/local/emhttp/webGui/scripts/notify \
            -e "borg-cold" -s "Borg Backup" \
            -d "Backup skipped: all cold storage drives offline" -i "alert" 2>/dev/null
        exit 1
        ;;
    *)
        echo "Pool status: $STATUS — unknown, skipping for safety"
        exit 1
        ;;
esac

# Verify write access
if ! touch "${ARCHIVE_PATH}/.preflight-test" 2>/dev/null; then
    echo "ERROR: Archive path not writable"
    /usr/local/emhttp/webGui/scripts/notify \
        -e "borg-cold" -s "Borg Backup" \
        -d "Backup skipped: archive path not writable" -i "alert" 2>/dev/null
    exit 1
fi
rm -f "${ARCHIVE_PATH}/.preflight-test"

# Create backup lock (tells watchdog not to modify pool)
echo $$ > "$LOCK_FILE"
echo "Backup lock acquired (PID $$)"

exit 0
