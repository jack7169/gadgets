#!/bin/bash
###############################################################################
# Phase 1: LUKS 4K Sector Reencrypt
#
# Converts Unraid array LUKS volumes from 512B → 4096B sector size in-place.
# No data loss. No reformatting. Filesystem stays mounted (online reencrypt).
# Crash-resilient via checksum journaling.
#
# Benchmark justification (WD SN850X 8TB NVMe):
#   LUKS 512B: 4227 MB/s write, 5346 MB/s read
#   LUKS 4K:   6189 MB/s write, 5978 MB/s read
#   Gain:      +46% write,      +12% read
#
# Usage:
#   bash phase1-luks-4k-reencrypt.sh --status        # Show current sector sizes
#   bash phase1-luks-4k-reencrypt.sh --disk 2         # Reencrypt disk 2 only
#   bash phase1-luks-4k-reencrypt.sh --all            # Reencrypt all 4 disks
#   bash phase1-luks-4k-reencrypt.sh --resume         # Resume interrupted run
#   bash phase1-luks-4k-reencrypt.sh --disk 2 --dry-run  # Show what would happen
#
# Requires: Array started, LUKS devices active (md1p1-md4p1), keyfile fetchable.
# Estimated time: ~3-5 hours per 7.3TB disk.
###############################################################################

set -o pipefail

# === Configuration ===
DISKS=(1 2 3 4)
STATE_FILE="/boot/config/custom-scripts/luks-4k-state"
HEADER_BACKUP_DIR="/boot/config/custom-scripts/luks-headers"
LOG_FILE="/var/log/luks-4k-reencrypt.log"
KEYFILE="/root/keyfile"
FETCH_KEY="/boot/custom/bin/fetch_key"
DELETE_KEY="/boot/custom/bin/delete_key"
NOTIFY="/usr/local/emhttp/webGui/scripts/notify"
COOLDOWN_TEMP=65  # Wait if NVMe composite temp exceeds this

# NVMe device mapping (for temperature monitoring)
declare -A NVME_DEV
NVME_DEV[1]=nvme3n1; NVME_DEV[2]=nvme2n1; NVME_DEV[3]=nvme1n1; NVME_DEV[4]=nvme0n1

# === Globals ===
DRY_RUN=false
BENCHMARKS=()

# === Logging ===
log() {
    local level="$1"; shift
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
    echo "$msg" >> "$LOG_FILE"
    echo "$msg"
}

die() {
    log "FATAL" "$*"
    send_notify "LUKS 4K reencrypt FAILED: $*" "alert"
    cleanup_keyfile
    exit 1
}

# === Notifications ===
send_notify() {
    local message="$1" severity="${2:-normal}"
    $NOTIFY -e "luks-4k" -s "LUKS Optimizer" -d "$message" -i "$severity" 2>/dev/null
}

# === Keyfile Management ===
ensure_keyfile() {
    if [ ! -f "$KEYFILE" ]; then
        log "INFO" "Fetching LUKS keyfile..."
        bash "$FETCH_KEY" || die "Failed to fetch keyfile"
    fi
    [ -f "$KEYFILE" ] || die "Keyfile not found at $KEYFILE"
}

cleanup_keyfile() {
    rm -f "$KEYFILE"
}

# === State Management ===
get_state() {
    [ -f "$STATE_FILE" ] && cat "$STATE_FILE" || echo "idle"
}

set_state() {
    echo "$1" > "$STATE_FILE"
    log "INFO" "State: $1"
}

# === Temperature Monitoring ===
get_nvme_temp() {
    local disk="$1"
    local dev="${NVME_DEV[$disk]}"
    nvme smart-log "/dev/$dev" 2>/dev/null | grep "^temperature" | head -1 | cut -d: -f2 | xargs | cut -d" " -f1
}

wait_for_cooldown() {
    local disk="$1"
    local temp
    temp=$(get_nvme_temp "$disk")
    if [ "${temp:-0}" -gt "$COOLDOWN_TEMP" ]; then
        log "INFO" "NVMe temp ${temp}C > ${COOLDOWN_TEMP}C, waiting for cooldown..."
        while true; do
            sleep 10
            temp=$(get_nvme_temp "$disk")
            [ "${temp:-0}" -le "$COOLDOWN_TEMP" ] && break
        done
        log "INFO" "Cooled to ${temp}C, proceeding"
    fi
}

# === Preflight Checks ===
check_disk_preflight() {
    local n="$1"
    local dm="md${n}p1"

    # Is the LUKS device active?
    if ! dmsetup info "$dm" >/dev/null 2>&1; then
        log "ERROR" "disk$n: LUKS device $dm is not active"
        return 1
    fi

    # Is it LUKS2?
    local version
    version=$(cryptsetup luksDump "/dev/$dm" 2>/dev/null | grep "^Version:" | awk '{print $2}')
    if [ "$version" != "2" ]; then
        log "ERROR" "disk$n: Expected LUKS2, got version $version"
        return 1
    fi

    # Current sector size?
    local sector
    sector=$(cryptsetup luksDump "/dev/$dm" 2>/dev/null | grep "sector:" | awk '{print $2}')
    if [ "$sector" = "4096" ]; then
        log "INFO" "disk$n: Already using 4096-byte sectors, skipping"
        return 2  # Already done
    fi
    if [ "$sector" != "512" ]; then
        log "ERROR" "disk$n: Unexpected sector size: $sector"
        return 1
    fi

    # btrfs health check
    local mnt="/mnt/disk${n}"
    if mountpoint -q "$mnt" 2>/dev/null; then
        local errors
        errors=$(btrfs device stats "$mnt" 2>/dev/null | awk '{sum += $NF} END {print sum}')
        if [ "${errors:-0}" -gt 0 ]; then
            log "WARN" "disk$n: btrfs has $errors errors — proceed with caution"
        fi
    fi

    # Verify keyfile works
    if ! cryptsetup open --test-passphrase --key-file "$KEYFILE" "/dev/$dm" 2>/dev/null; then
        log "ERROR" "disk$n: Keyfile does not unlock $dm"
        return 1
    fi

    log "INFO" "disk$n: Preflight OK (LUKS2, 512B sectors, keyfile valid)"
    return 0
}

# === LUKS Header Backup ===
backup_header() {
    local n="$1"
    local dm="md${n}p1"
    mkdir -p "$HEADER_BACKUP_DIR"
    local backup_file="${HEADER_BACKUP_DIR}/${dm}_$(date +%Y%m%d_%H%M%S).bin"

    log "INFO" "disk$n: Backing up LUKS header to $backup_file"
    cryptsetup luksHeaderBackup "/dev/$dm" --header-backup-file "$backup_file" \
        || die "disk$n: Header backup failed"
    log "INFO" "disk$n: Header backup saved ($(du -h "$backup_file" | cut -f1))"
}

# === Benchmark ===
run_benchmark() {
    local n="$1"
    local dm="md${n}p1"
    local label="$2"

    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    local speed
    speed=$(dd if="/dev/mapper/$dm" of=/dev/null bs=1M count=2048 iflag=direct 2>&1 | grep -o '[0-9.]* [GM]B/s')
    log "INFO" "disk$n [$label]: Read speed = $speed"
    echo "$speed"
}

# === Reencrypt One Disk ===
reencrypt_disk() {
    local n="$1"
    local dm="md${n}p1"

    log "INFO" "========================================"
    log "INFO" "REENCRYPTING disk$n ($dm) → 4K sectors"
    log "INFO" "========================================"

    # Preflight
    check_disk_preflight "$n"
    local rc=$?
    [ "$rc" -eq 2 ] && return 0  # Already 4K
    [ "$rc" -ne 0 ] && return 1  # Failed preflight

    # Temperature check
    wait_for_cooldown "$n"

    # Benchmark before
    local before_speed
    before_speed=$(run_benchmark "$n" "BEFORE (512B)")

    # Backup header
    backup_header "$n"

    if $DRY_RUN; then
        log "INFO" "disk$n: DRY RUN — would execute:"
        log "INFO" "  cryptsetup reencrypt --key-file $KEYFILE --sector-size 4096 --keep-key --resilience checksum --batch-mode $dm"
        return 0
    fi

    # Set state
    set_state "reencrypting:disk$n"
    send_notify "Starting LUKS 4K reencrypt on disk$n — estimated 3-5 hours" "normal"

    # THE REENCRYPT
    local start_time
    start_time=$(date +%s)

    cryptsetup reencrypt \
        --key-file "$KEYFILE" \
        --sector-size 4096 \
        --keep-key \
        --resilience checksum \
        --progress-frequency 30 \
        --batch-mode \
        "$dm" 2>&1 | while IFS= read -r line; do
            log "PROGRESS" "disk$n: $line"
        done

    local reencrypt_rc=${PIPESTATUS[0]}
    local end_time
    end_time=$(date +%s)
    local duration=$(( (end_time - start_time) / 60 ))

    if [ "$reencrypt_rc" -ne 0 ]; then
        die "disk$n: Reencrypt failed (exit $reencrypt_rc) after ${duration} minutes"
    fi

    log "INFO" "disk$n: Reencrypt completed in ${duration} minutes"

    # Verify new sector size
    local new_sector
    new_sector=$(cryptsetup luksDump "/dev/$dm" 2>/dev/null | grep "sector:" | awk '{print $2}')
    if [ "$new_sector" != "4096" ]; then
        die "disk$n: Verification failed — sector size is $new_sector, expected 4096"
    fi
    log "INFO" "disk$n: Verified sector size = 4096"

    # Re-apply performance flags
    log "INFO" "disk$n: Applying performance flags..."
    cryptsetup refresh \
        --allow-discards \
        --perf-no_read_workqueue \
        --perf-no_write_workqueue \
        --perf-submit_from_crypt_cpus \
        --persistent \
        --key-file "$KEYFILE" \
        "$dm" 2>/dev/null
    log "INFO" "disk$n: Performance flags applied"

    # Benchmark after
    local after_speed
    after_speed=$(run_benchmark "$n" "AFTER (4K)")

    # Record result
    BENCHMARKS+=("disk$n: $before_speed → $after_speed (${duration}min)")
    send_notify "disk$n reencrypt complete: $before_speed → $after_speed (${duration}min)" "normal"

    set_state "done:disk$n"
    return 0
}

# === Status ===
show_status() {
    echo "LUKS Sector Size Status"
    echo "======================="
    for n in "${DISKS[@]}"; do
        local dm="md${n}p1"
        if dmsetup info "$dm" >/dev/null 2>&1; then
            local sector
            sector=$(cryptsetup luksDump "/dev/$dm" 2>/dev/null | grep "sector:" | awk '{print $2}')
            local uuid
            uuid=$(cryptsetup luksDump "/dev/$dm" 2>/dev/null | grep "^UUID:" | awk '{print $2}')
            local flags
            flags=$(cryptsetup luksDump "/dev/$dm" 2>/dev/null | grep "^Flags:" | cut -d: -f2 | xargs)
            printf "  disk%d (%-6s): sector=%s  uuid=%s  flags=[%s]\n" "$n" "$dm" "${sector}B" "$uuid" "$flags"
        else
            printf "  disk%d (%-6s): NOT ACTIVE\n" "$n" "$dm"
        fi
    done
    echo ""
    echo "State: $(get_state)"
    [ -f "$LOG_FILE" ] && echo "Log: $LOG_FILE ($(wc -l < "$LOG_FILE") lines)"
}

# === Main ===
main() {
    local target_disk=""
    local run_all=false
    local resume=false
    local show_status_only=false

    # Parse args
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --disk)     target_disk="$2"; shift 2 ;;
            --all)      run_all=true; shift ;;
            --resume)   resume=true; shift ;;
            --status)   show_status_only=true; shift ;;
            --dry-run)  DRY_RUN=true; shift ;;
            -h|--help)
                echo "Usage: bash $0 [--disk N] [--all] [--status] [--resume] [--dry-run]"
                exit 0
                ;;
            *)          echo "Unknown option: $1"; exit 1 ;;
        esac
    done

    if $show_status_only; then
        show_status
        exit 0
    fi

    # Must be root
    [ "$(id -u)" -eq 0 ] || die "Must run as root"

    log "INFO" "========================================="
    log "INFO" "Phase 1: LUKS 4K Sector Reencrypt"
    log "INFO" "$(date)"
    log "INFO" "========================================="

    # Ensure keyfile
    ensure_keyfile

    # Build disk list
    local disk_list=()
    if [ -n "$target_disk" ]; then
        disk_list=("$target_disk")
    elif $run_all; then
        disk_list=("${DISKS[@]}")
    elif $resume; then
        local state
        state=$(get_state)
        if [[ "$state" == reencrypting:disk* ]]; then
            local resume_disk="${state##*disk}"
            log "INFO" "Resuming from disk$resume_disk"
            # cryptsetup reencrypt --resume-only handles the actual resume
            disk_list=("$resume_disk")
            # Add remaining disks
            local found=false
            for d in "${DISKS[@]}"; do
                if $found; then
                    disk_list+=("$d")
                fi
                [ "$d" = "$resume_disk" ] && found=true
            done
        else
            die "No reencrypt in progress to resume (state: $state)"
        fi
    else
        echo "Specify --disk N, --all, or --resume"
        echo "Use --status to see current state"
        exit 1
    fi

    log "INFO" "Target disks: ${disk_list[*]}"
    $DRY_RUN && log "INFO" "DRY RUN MODE — no changes will be made"

    # Process each disk
    local failed=0
    for n in "${disk_list[@]}"; do
        reencrypt_disk "$n" || failed=$((failed + 1))
    done

    # Summary
    log "INFO" "========================================="
    log "INFO" "COMPLETE — ${#disk_list[@]} disks processed, $failed failed"
    for b in "${BENCHMARKS[@]}"; do
        log "INFO" "  $b"
    done
    log "INFO" "========================================="

    if [ "$failed" -eq 0 ]; then
        set_state "idle"
        send_notify "Phase 1 complete: all ${#disk_list[@]} disks converted to 4K sectors" "normal"
    else
        send_notify "Phase 1 finished with $failed failures — check log" "alert"
    fi

    cleanup_keyfile

    # Show final status
    show_status
}

main "$@"
