#!/bin/bash
###############################################################################
# array_start.sh — Starts borg-cold watchdog daemon
#
# Replaces the old polling-based mergerfs setup. The watchdog daemon handles:
# - Waiting for USB drives to mount
# - Creating/managing the mergerfs pool
# - Drive health monitoring
# - Hotplug/disconnect handling
# - Starting the Borg container
###############################################################################

PIDFILE="/var/run/borg-cold/watchdog.pid"
DAEMON="/boot/config/plugins/borg-cold/borg-cold-watchdog"

mkdir -p /var/run/borg-cold/health

# Check if already running
if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    logger "borg-cold: watchdog already running (PID $(cat "$PIDFILE"))"
    exit 0
fi

# Start daemon (boot drive is FAT32, can't chmod +x — invoke with bash)
if [[ -f "$DAEMON" ]]; then
    nohup bash "$DAEMON" >> /var/log/borg-cold-watchdog.log 2>&1 &
    logger "borg-cold: watchdog started (PID $!)"
else
    logger "borg-cold: ERROR — daemon not found at $DAEMON"
    exit 1
fi
