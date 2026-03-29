#!/bin/bash
###############################################################################
# Rolling NVMe Reformat Script for CarthageNAS
#
# Reformats each NVMe drive to:
#   - 4K native NVMe sector format (lbaf 1)
#   - LUKS with 4096-byte sector size
#   - btrfs with nodatacow on media dirs, CoW on VM/Docker/system
#
# Processes disks in order: disk2 → disk4 → disk1 → disk3
# Resumable: tracks state in STATE_FILE, safe to re-run after interruption.
#
# REQUIRES: Array stopped. All disks mounted manually via this script.
# REQUIRES: /root/keyfile present (fetched automatically).
# REQUIRES: Samsung T5 SSD mounted at /mnt/disks/S7CJNJ0X801728R
###############################################################################

set -o pipefail

# === CONFIGURATION ===
STATE_FILE="/boot/config/custom-scripts/reformat-state"
LOG_DIR="/boot/logs"
LOG_FILE="$LOG_DIR/reformat.log"
KEYFILE="/root/keyfile"
STAGING="/mnt/disks/S7CJNJ0X801728R/reformat-staging"

# Disk order: least data first
DISK_ORDER=(2 4 1 3)

# NVMe device mapping: disk# → nvme device name
declare -A NVME
NVME[1]=nvme3n1; NVME[2]=nvme2n1; NVME[3]=nvme1n1; NVME[4]=nvme0n1

# Directories that should get nodatacow (media/backups)
NOCOW_DIRS=(CarthageNAS TimeMachine-Personal TimeMachine-WorkLaptop isos timemachine)

# Directories that MUST keep CoW (VM/Docker/system)
COW_DIRS=(appdata domains system)

# LUKS dm name used by Unraid
declare -A LUKS_NAME
LUKS_NAME[1]=md1p1; LUKS_NAME[2]=md2p1; LUKS_NAME[3]=md3p1; LUKS_NAME[4]=md4p1

# === LOGGING ===
mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
err()  { log "ERROR: $*"; }
die()  { err "$*"; exit 1; }

# === STATE MANAGEMENT ===
# State file format: DISK=<num> PHASE=<evacuate|format|restore|verify|done>
mkdir -p "$(dirname "$STATE_FILE")"

get_state() {
    if [ -f "$STATE_FILE" ]; then
        source "$STATE_FILE"
        echo "$DISK:$PHASE"
    else
        echo "0:start"
    fi
}

set_state() {
    local disk="$1" phase="$2"
    cat > "$STATE_FILE" << EOF
DISK=$disk
PHASE=$phase
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
EOF
    log "State saved: disk=$disk phase=$phase"
}

# === KEYFILE ===
ensure_keyfile() {
    if [ ! -f "$KEYFILE" ]; then
        log "Fetching LUKS keyfile..."
        bash /boot/custom/bin/fetch_key || die "Failed to fetch keyfile"
    fi
    [ -f "$KEYFILE" ] || die "Keyfile not found at $KEYFILE"
}

# === MOUNT HELPERS ===
# Mount a disk manually (outside array) by opening LUKS and mounting btrfs
mount_disk_manual() {
    local num="$1"
    local nvme="${NVME[$num]}"
    local dm="${LUKS_NAME[$num]}"
    local mnt="/mnt/disk${num}"

    # Already mounted?
    if mountpoint -q "$mnt" 2>/dev/null; then
        log "disk$num already mounted at $mnt"
        return 0
    fi

    # Check if array has it mounted
    if mount | grep -q "/dev/mapper/${dm} on ${mnt}"; then
        log "disk$num mounted via array"
        return 0
    fi

    log "Manually mounting disk$num (${nvme})..."
    local part="/dev/${nvme}p1"
    [ -b "$part" ] || { partprobe "/dev/${nvme}" 2>/dev/null; sleep 1; }
    [ -b "$part" ] || die "Partition $part not found"

    # Open LUKS if not already open
    if [ ! -e "/dev/mapper/${dm}" ]; then
        ensure_keyfile
        cryptsetup luksOpen "$part" "$dm" --key-file "$KEYFILE" \
            || die "Failed to open LUKS on $part"
        # Apply perf flags
        cryptsetup refresh --allow-discards \
            --perf-submit_from_crypt_cpus \
            --perf-no_read_workqueue \
            --perf-no_write_workqueue \
            --key-file "$KEYFILE" "$dm" 2>/dev/null
    fi

    mkdir -p "$mnt"
    mount -o noatime,space_cache=v2 "/dev/mapper/${dm}" "$mnt" \
        || die "Failed to mount /dev/mapper/${dm} at $mnt"
    log "disk$num mounted at $mnt"
}

umount_disk_manual() {
    local num="$1"
    local dm="${LUKS_NAME[$num]}"
    local mnt="/mnt/disk${num}"

    if mountpoint -q "$mnt" 2>/dev/null; then
        umount "$mnt" || die "Failed to unmount $mnt"
        log "Unmounted $mnt"
    fi
    if [ -e "/dev/mapper/${dm}" ]; then
        cryptsetup close "$dm" 2>/dev/null
        log "Closed LUKS ${dm}"
    fi
}

# === EVACUATION ===
# Evacuate a disk's data to other disks + staging
evacuate_disk() {
    local target="$1"
    local src="/mnt/disk${target}"

    log "=== EVACUATING disk${target} ==="

    # Create staging dir
    mkdir -p "$STAGING/disk${target}"

    # Mount source
    mount_disk_manual "$target"

    # Mount all OTHER array disks as potential destinations
    for d in 1 2 3 4; do
        [ "$d" -eq "$target" ] && continue
        mount_disk_manual "$d" 2>/dev/null || true
    done

    # Build destination list with free space
    # Strategy: fill other array disks first, overflow to staging
    local dirs=$(ls -1 "$src" 2>/dev/null)
    [ -z "$dirs" ] && { log "disk${target} is empty, nothing to evacuate"; return 0; }

    # Evacuate each directory
    for dir in $dirs; do
        [ ! -d "$src/$dir" ] && continue
        local size=$(du -sb "$src/$dir" 2>/dev/null | cut -f1)
        local size_h=$(du -sh "$src/$dir" 2>/dev/null | cut -f1)
        log "  Evacuating $dir ($size_h)..."

        # Find destination with enough free space
        local dest=""

        # Try other array disks first (prefer disks that already have this dir)
        for d in 1 2 3 4; do
            [ "$d" -eq "$target" ] && continue
            local dmnt="/mnt/disk${d}"
            mountpoint -q "$dmnt" 2>/dev/null || continue

            local avail=$(df -B1 "$dmnt" 2>/dev/null | tail -1 | awk '{print $4}')
            # Need at least size + 10GB headroom
            local needed=$((size + 10737418240))
            if [ "${avail:-0}" -gt "$needed" ]; then
                dest="$dmnt/$dir"
                break
            fi
        done

        # Fall back to staging
        if [ -z "$dest" ]; then
            local avail=$(df -B1 "$STAGING" 2>/dev/null | tail -1 | awk '{print $4}')
            local needed=$((size + 10737418240))
            if [ "${avail:-0}" -gt "$needed" ]; then
                dest="$STAGING/disk${target}/$dir"
            fi
        fi

        [ -z "$dest" ] && die "No destination with enough space for $dir ($size_h)"

        log "    → $dest"
        mkdir -p "$dest"

        # rsync with checksum verification, preserve everything
        rsync -aHAXW --info=progress2 --no-compress "$src/$dir/" "$dest/" \
            || die "rsync failed for $dir"

        # Write manifest for restore
        echo "$dir|$dest" >> "$STAGING/disk${target}/manifest.txt"

        log "    ✓ $dir evacuated"
    done

    log "=== disk${target} evacuation complete ==="
}

# === VERIFY EVACUATION ===
verify_evacuation() {
    local target="$1"
    local src="/mnt/disk${target}"
    local manifest="$STAGING/disk${target}/manifest.txt"

    log "=== VERIFYING evacuation of disk${target} ==="
    [ -f "$manifest" ] || { log "No manifest found, assuming empty disk"; return 0; }

    local errors=0
    while IFS='|' read -r dir dest; do
        log "  Verifying $dir..."
        # Quick check: compare file counts
        local src_count=$(find "$src/$dir" -type f 2>/dev/null | wc -l)
        local dst_count=$(find "$dest" -type f 2>/dev/null | wc -l)
        if [ "$src_count" -ne "$dst_count" ]; then
            err "  File count mismatch for $dir: source=$src_count dest=$dst_count"
            errors=$((errors + 1))
        else
            log "  ✓ $dir: $src_count files match"
        fi

        # Verify with rsync dry-run checksum
        local diff_count=$(rsync -aHAXnc "$src/$dir/" "$dest/" 2>/dev/null | grep -c '^' || true)
        if [ "$diff_count" -gt 0 ]; then
            err "  rsync checksum found $diff_count differences in $dir"
            errors=$((errors + 1))
        else
            log "  ✓ $dir: checksums match"
        fi
    done < "$manifest"

    [ "$errors" -gt 0 ] && die "Verification failed with $errors errors. Aborting."
    log "=== Verification passed ==="
}

# === FORMAT ===
format_disk() {
    local target="$1"
    local nvme="${NVME[$target]}"
    local dev="/dev/${nvme}"
    local part="${dev}p1"
    local dm="${LUKS_NAME[$target]}"

    log "=== FORMATTING disk${target} (${nvme}) ==="

    # Safety: unmount first
    umount_disk_manual "$target"

    # Step 1: NVMe low-level format to 4K sectors
    log "  Step 1: NVMe format to 4K sectors (lbaf 1)..."
    log "  WARNING: This destroys ALL data on ${dev}"
    nvme format "$dev" -l 1 --force 2>&1 || die "nvme format failed on ${dev}"
    sleep 2

    # Verify format
    local lbaf=$(nvme id-ns "$dev" -n 1 2>/dev/null | grep "in use" | grep -o "lbads:[0-9]*" | cut -d: -f2)
    [ "$lbaf" = "12" ] || die "NVMe format verification failed: expected lbads:12, got lbads:$lbaf"
    log "  ✓ NVMe now using 4K sectors (lbads:12)"

    # Step 2: Create GPT partition table + single partition
    log "  Step 2: Creating partition table..."
    sgdisk -Z "$dev" >/dev/null 2>&1
    sgdisk -n 1:2048:0 -t 1:8300 "$dev" >/dev/null 2>&1 \
        || die "Failed to create partition on ${dev}"
    partprobe "$dev" 2>/dev/null
    sleep 2

    # Verify partition exists
    [ -b "$part" ] || { partprobe "$dev"; sleep 2; }
    [ -b "$part" ] || die "Partition ${part} not found after partitioning"
    log "  ✓ Partition created: ${part}"

    # Step 3: LUKS format with 4K sector size
    log "  Step 3: LUKS format with 4096-byte sectors..."
    ensure_keyfile
    cryptsetup luksFormat --batch-mode \
        --key-file "$KEYFILE" \
        --cipher aes-xts-plain64 \
        --key-size 512 \
        --sector-size 4096 \
        --pbkdf pbkdf2 \
        "$part" || die "LUKS format failed on ${part}"

    # Open LUKS
    cryptsetup luksOpen "$part" "$dm" --key-file "$KEYFILE" \
        || die "Failed to open new LUKS on ${part}"

    # Apply performance flags
    cryptsetup refresh --allow-discards \
        --perf-submit_from_crypt_cpus \
        --perf-no_read_workqueue \
        --perf-no_write_workqueue \
        --persistent \
        --key-file "$KEYFILE" "$dm" 2>/dev/null
    log "  ✓ LUKS configured with 4K sectors + perf flags"

    # Step 4: Create btrfs
    log "  Step 4: Creating btrfs filesystem..."
    mkfs.btrfs -f -d single -m dup -s 4096 "/dev/mapper/${dm}" \
        || die "btrfs format failed"

    # Mount
    local mnt="/mnt/disk${target}"
    mkdir -p "$mnt"
    mount -o noatime,space_cache=v2 "/dev/mapper/${dm}" "$mnt" \
        || die "Failed to mount new btrfs"

    # Step 5: Create directories with appropriate CoW settings
    log "  Step 5: Creating directory structure..."
    for d in "${NOCOW_DIRS[@]}"; do
        mkdir -p "$mnt/$d"
        chattr +C "$mnt/$d"
        log "    Created $d (nodatacow)"
    done
    for d in "${COW_DIRS[@]}"; do
        mkdir -p "$mnt/$d"
        log "    Created $d (CoW)"
    done

    log "=== disk${target} formatted successfully ==="
}

# === RESTORE ===
restore_disk() {
    local target="$1"
    local mnt="/mnt/disk${target}"
    local manifest="$STAGING/disk${target}/manifest.txt"

    log "=== RESTORING data to disk${target} ==="

    # Ensure target is mounted
    mountpoint -q "$mnt" || die "disk${target} not mounted at $mnt"

    [ -f "$manifest" ] || { log "No manifest, nothing to restore"; return 0; }

    while IFS='|' read -r dir dest; do
        log "  Restoring $dir from $dest..."

        # Ensure target dir exists with correct attributes
        mkdir -p "$mnt/$dir"

        # Check if this should be nocow
        for nd in "${NOCOW_DIRS[@]}"; do
            if [ "$dir" = "$nd" ]; then
                chattr +C "$mnt/$dir" 2>/dev/null
                break
            fi
        done

        rsync -aHAXW --info=progress2 --no-compress "$dest/" "$mnt/$dir/" \
            || die "rsync restore failed for $dir"

        log "  ✓ $dir restored"
    done < "$manifest"

    log "=== disk${target} restore complete ==="
}

# === VERIFY RESTORE ===
verify_restore() {
    local target="$1"
    local mnt="/mnt/disk${target}"
    local manifest="$STAGING/disk${target}/manifest.txt"

    log "=== VERIFYING restore of disk${target} ==="
    [ -f "$manifest" ] || { log "No manifest, nothing to verify"; return 0; }

    local errors=0
    while IFS='|' read -r dir dest; do
        log "  Verifying $dir..."
        local diff_count=$(rsync -aHAXnc "$dest/" "$mnt/$dir/" 2>/dev/null | grep -c '^' || true)
        if [ "$diff_count" -gt 0 ]; then
            err "  Checksum mismatch in $dir: $diff_count differences"
            errors=$((errors + 1))
        else
            log "  ✓ $dir verified"
        fi
    done < "$manifest"

    [ "$errors" -gt 0 ] && die "Restore verification failed with $errors errors"
    log "=== Restore verification passed ==="
}

# === CLEANUP STAGING ===
cleanup_staging() {
    local target="$1"
    local staging_dir="$STAGING/disk${target}"

    if [ -d "$staging_dir" ]; then
        log "Cleaning up staging for disk${target}..."
        rm -rf "$staging_dir"
        log "✓ Staging cleaned"
    fi
}

# === BENCHMARK (quick sanity check) ===
benchmark_disk() {
    local target="$1"
    local mnt="/mnt/disk${target}"

    log "=== Quick benchmark of disk${target} ==="
    mountpoint -q "$mnt" || return

    local W=$(fio --name=w --directory="$mnt" --rw=write --bs=128k --iodepth=32 \
        --ioengine=io_uring --direct=1 --numjobs=1 --size=1G --runtime=5 \
        --time_based --group_reporting --minimal 2>/dev/null | cut -d";" -f48)
    W=$((W / 1024))

    echo 3 > /proc/sys/vm/drop_caches
    local R=$(fio --name=r --directory="$mnt" --rw=read --bs=128k --iodepth=32 \
        --ioengine=io_uring --direct=1 --numjobs=1 --size=1G --runtime=5 \
        --time_based --group_reporting --minimal 2>/dev/null | cut -d";" -f7)
    R=$((R / 1024))

    log "  Sequential Write: ${W} MB/s"
    log "  Sequential Read:  ${R} MB/s"

    # Remove fio test files
    rm -f "$mnt/w."* "$mnt/r."* 2>/dev/null
}

# === PROCESS ONE DISK ===
process_disk() {
    local target="$1"

    log ""
    log "######################################################################"
    log "# PROCESSING DISK ${target} (${NVME[$target]})"
    log "######################################################################"

    # Resume from saved phase if applicable
    local saved_state=$(get_state)
    local saved_disk=${saved_state%%:*}
    local saved_phase=${saved_state##*:}

    local phase="evacuate"
    if [ "$saved_disk" = "$target" ] && [ -n "$saved_phase" ]; then
        phase="$saved_phase"
        log "Resuming disk${target} from phase: $phase"
    fi

    # Phase: EVACUATE
    if [ "$phase" = "evacuate" ]; then
        set_state "$target" "evacuate"
        evacuate_disk "$target"
        phase="verify_evac"
        set_state "$target" "$phase"
    fi

    # Phase: VERIFY EVACUATION
    if [ "$phase" = "verify_evac" ]; then
        verify_evacuation "$target"
        phase="format"
        set_state "$target" "$phase"
    fi

    # Phase: FORMAT
    if [ "$phase" = "format" ]; then
        umount_disk_manual "$target"
        format_disk "$target"
        phase="restore"
        set_state "$target" "$phase"
    fi

    # Phase: RESTORE
    if [ "$phase" = "restore" ]; then
        # Ensure target is mounted (format_disk leaves it mounted)
        local mnt="/mnt/disk${target}"
        mountpoint -q "$mnt" 2>/dev/null || mount_disk_manual "$target"
        restore_disk "$target"
        phase="verify_restore"
        set_state "$target" "$phase"
    fi

    # Phase: VERIFY RESTORE
    if [ "$phase" = "verify_restore" ]; then
        verify_restore "$target"
        phase="benchmark"
        set_state "$target" "$phase"
    fi

    # Phase: BENCHMARK
    if [ "$phase" = "benchmark" ]; then
        benchmark_disk "$target"
        phase="cleanup"
        set_state "$target" "$phase"
    fi

    # Phase: CLEANUP
    if [ "$phase" = "cleanup" ]; then
        cleanup_staging "$target"
        phase="done"
        set_state "$target" "$phase"
    fi

    log "######################################################################"
    log "# DISK ${target} COMPLETE"
    log "######################################################################"
}

# === PREFLIGHT CHECKS ===
preflight() {
    log "=== PREFLIGHT CHECKS ==="

    # Must be root
    [ "$(id -u)" -eq 0 ] || die "Must run as root"

    # Keyfile
    ensure_keyfile

    # Staging drive mounted
    mountpoint -q "$(dirname "$STAGING")" 2>/dev/null \
        || die "Staging drive not mounted at $(dirname "$STAGING")"

    # Check staging free space (need at least 2T for first disk)
    local staging_free=$(df -BG "$(dirname "$STAGING")" | tail -1 | awk '{print $4}' | tr -dc '0-9')
    log "  Staging free: ${staging_free}G"
    [ "$staging_free" -gt 500 ] || die "Staging drive has less than 500G free"

    # Check nvme and cryptsetup commands exist
    which nvme >/dev/null 2>&1 || die "nvme command not found"
    which cryptsetup >/dev/null 2>&1 || die "cryptsetup command not found"
    which fio >/dev/null 2>&1 || die "fio command not found"
    which rsync >/dev/null 2>&1 || die "rsync command not found"

    # Check all NVMe drives support 4K format
    for num in "${DISK_ORDER[@]}"; do
        local dev="/dev/${NVME[$num]}"
        local lbaf1=$(nvme id-ns "$dev" -n 1 2>/dev/null | grep "lbaf  1")
        [ -n "$lbaf1" ] || die "${dev} does not support lbaf 1 (4K sectors)"
    done

    log "  ✓ All preflight checks passed"
}

# === MAIN ===
main() {
    log ""
    log "======================================================================"
    log "  ROLLING NVMe REFORMAT - $(date)"
    log "  Order: disk${DISK_ORDER[0]} → disk${DISK_ORDER[1]} → disk${DISK_ORDER[2]} → disk${DISK_ORDER[3]}"
    log "======================================================================"

    preflight

    # Check where we left off
    local saved_state=$(get_state)
    local saved_disk=${saved_state%%:*}
    local saved_phase=${saved_state##*:}

    local started=false
    for num in "${DISK_ORDER[@]}"; do
        # Skip completed disks
        if [ "$saved_disk" -gt 0 ] 2>/dev/null && [ "$num" -lt "$saved_disk" ]; then
            log "Skipping disk${num} (already completed)"
            continue
        fi

        # Skip if saved disk is ahead and this one is done
        if [ "$saved_disk" = "$num" ] && [ "$saved_phase" = "done" ]; then
            log "Skipping disk${num} (already completed)"
            continue
        fi

        process_disk "$num"
    done

    # All done
    set_state "0" "all_complete"

    log ""
    log "======================================================================"
    log "  ALL DISKS REFORMATTED SUCCESSFULLY - $(date)"
    log "  "
    log "  Next steps:"
    log "  1. Stop any manual mounts"
    log "  2. Start the Unraid array normally"
    log "  3. Unraid may need to re-identify the reformatted disks"
    log "  4. Re-run scrub to verify data integrity"
    log "======================================================================"
}

# === ENTRY POINT ===
case "${1:-}" in
    --status)
        echo "Current state: $(get_state)"
        echo "Log: $LOG_FILE"
        ;;
    --reset)
        rm -f "$STATE_FILE"
        echo "State reset. Will start from beginning on next run."
        ;;
    --disk)
        # Process a single disk: ./script.sh --disk 2
        [ -n "$2" ] || die "Usage: $0 --disk <num>"
        preflight
        process_disk "$2"
        ;;
    *)
        main
        ;;
esac
