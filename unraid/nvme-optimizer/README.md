# NVMe Optimizer for Unraid

Tools for squeezing maximum performance from NVMe drives in an Unraid array with LUKS encryption.

## Problem

4x WD SN850X NVMe drives rated at 7.2 GB/s were delivering only 1.5 GB/s through the Unraid stack. Benchmarking revealed two major bottlenecks:

| Layer | Read Speed | Overhead |
|-------|-----------|----------|
| Raw NVMe (QD=32) | 6,573 MB/s | baseline |
| + Unraid md layer | 2,200 MB/s | -31% |
| + LUKS 512B sectors | 1,500 MB/s | -32% |
| + btrfs CoW | varies | -65% writes |
| + shfs FUSE (/mnt/user) | 1,000 MB/s | additional |

## Solutions

### Phase 1: LUKS 4K Sector Reencrypt (`phase1-luks-4k-reencrypt.sh`)

Converts LUKS encryption from 512-byte to 4096-byte sector size **in-place, without data loss**. The drive stays mounted during the operation.

**Why it helps:** With 512B sectors, every 4K filesystem block requires 8 separate encryption operations. With 4K sectors, it's 1:1. Benchmarks on a test partition showed:

| Metric | LUKS 512B | LUKS 4K | Improvement |
|--------|-----------|---------|-------------|
| Sequential Write | 4,227 MB/s | 6,189 MB/s | **+46%** |
| Sequential Read | 5,346 MB/s | 5,978 MB/s | **+12%** |
| + XFS Write | 3,840 MB/s | 5,997 MB/s | **+56%** |
| + XFS Read | 4,192 MB/s | 5,085 MB/s | **+21%** |
| + btrfs nocow Write | 3,509 MB/s | 5,666 MB/s | **+61%** |

**Usage:**
```bash
# Check current state
bash phase1-luks-4k-reencrypt.sh --status

# Dry run (shows what would happen)
bash phase1-luks-4k-reencrypt.sh --disk 2 --dry-run

# Reencrypt one disk (~3-5 hours per 7.3TB)
bash phase1-luks-4k-reencrypt.sh --disk 2

# Reencrypt all disks sequentially
bash phase1-luks-4k-reencrypt.sh --all

# Resume after interruption
bash phase1-luks-4k-reencrypt.sh --resume
```

**Safety:** Backs up LUKS headers before each disk. Crash-resilient via checksum journaling. Resumable.

### Phase 2: Rolling NVMe Reformat (`phase2-rolling-reformat.sh`)

Full reformat of each NVMe drive: 4K native NVMe sector format + 4K LUKS + btrfs with targeted nodatacow. One disk at a time, data migrated via remaining disks + external staging.

**Run Phase 2 after a full Borg backup.** Phase 1 is safe (in-place, no data loss). Phase 2 requires data evacuation per disk.

### Borg Cold Storage Watchdog (`borg-cold-watchdog/`)

Manages the mergerfs pool combining external USB drives (WDC HDD + Samsung T5 SSD) for Borg backup storage. Handles USB hotplug, drive health monitoring, automatic pool degradation/recovery, and Borg backup gating.

See [borg-cold-watchdog/](borg-cold-watchdog/) for details.

## Environment

- **Server:** CarthageNAS
- **OS:** Unraid 6.12.54
- **CPU:** Intel Core Ultra 9 285HX (24 cores)
- **RAM:** 128GB
- **Drives:** 4x WD SN850X 8TB NVMe (PCIe Gen4 x4)
- **Encryption:** LUKS2 (aes-xts-plain64)
- **Filesystem:** btrfs

## Deployment

Copy scripts to the Unraid boot drive:
```bash
scp phase1-luks-4k-reencrypt.sh root@carthagenas.local:/boot/config/custom-scripts/
scp phase2-rolling-reformat.sh root@carthagenas.local:/boot/config/custom-scripts/
```

Scripts on `/boot/config/` persist across reboots (USB boot drive). Always invoke with `bash` (FAT32 doesn't support execute permissions).

## Full Benchmark Results

See [benchmarks/benchmark-results.md](benchmarks/benchmark-results.md) for the complete dataset from testing.
