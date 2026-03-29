#!/bin/bash
###############################################################################
# borg-postflight.sh — Post-backup cleanup for Borg
#
# Called after Borg backup completes (success or failure).
# Removes backup lock so the watchdog can resume pool management.
###############################################################################

RUN_DIR="/var/run/borg-cold"
LOCK_FILE="${RUN_DIR}/backup.lock"

rm -f "$LOCK_FILE"
echo "Backup lock released"

# Log completion
BORG_EXIT=${1:-unknown}
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Borg backup finished (exit: $BORG_EXIT)" >> /var/log/borg-cold-watchdog.log

if [ "$BORG_EXIT" = "0" ]; then
    /usr/local/emhttp/webGui/scripts/notify \
        -e "borg-cold" -s "Borg Backup" \
        -d "Backup completed successfully" -i "normal" 2>/dev/null
elif [ "$BORG_EXIT" = "1" ]; then
    /usr/local/emhttp/webGui/scripts/notify \
        -e "borg-cold" -s "Borg Backup" \
        -d "Backup completed with warnings" -i "warning" 2>/dev/null
else
    /usr/local/emhttp/webGui/scripts/notify \
        -e "borg-cold" -s "Borg Backup" \
        -d "Backup failed (exit code: $BORG_EXIT)" -i "alert" 2>/dev/null
fi

exit 0
