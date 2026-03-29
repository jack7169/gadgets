# Benchmark Results — CarthageNAS NVMe Optimization

**Date:** 2026-03-29
**Hardware:** Intel Core Ultra 9 285HX, 4x WD SN850X 8TB NVMe, 128GB RAM
**OS:** Unraid 6.12.54, Kernel 6.12.54
**Test tool:** fio 3.38, io_uring engine, QD=32, 128K blocks, 5s runtime, cooldown to <63C between tests

## Full Filesystem Benchmark Matrix

| # | Config | SeqW MB/s | SeqR MB/s | Rnd4KW IOPS | Rnd4KR IOPS | Thermals |
|---|--------|-----------|-----------|-------------|-------------|----------|
| 1 | Raw NVMe | 6,275 | 6,573 | 955K | 465K | 60>66C |
| 2 | LUKS only (512B, perf flags) | 5,349 | 7,817* | 1,028K* | 1,154K* | 60>60C |
| 3 | btrfs CoW (no LUKS) | 3,044 | 6,173 | 112K | 324K | 60>66C |
| 4 | btrfs nodatacow (no LUKS) | 6,287 | 6,612 | 234K | 364K | 61>67C |
| 5 | **btrfs CoW + LUKS [CURRENT]** | **2,261** | **4,847** | **96K** | **225K** | 60>64C |
| 6 | btrfs nodatacow + LUKS | 3,345 | 4,898 | 157K | 231K | 61>64C |
| 7 | XFS (no LUKS) | 6,314 | 6,637 | 417K | 527K | 62>67C |
| 8 | XFS + LUKS | 3,768 | 3,851 | 184K | 257K | 62>64C |
| 9 | ext4 (no LUKS) | 6,281 | 6,631 | 568K | 440K | 62>67C |
| 10 | ext4 + LUKS | 3,248 | 3,550 | 221K | 241K | 62>65C |

*Test 2 reads appear cached (faster than raw). Take with grain of salt.

## LUKS 512B vs 4K Sector Comparison

Controlled test on 109GB partition, thermal-managed, same drive.

| Config | 512B SeqW | 4K SeqW | **Improvement** |
|--------|-----------|---------|-----------------|
| Block device (no FS) | 4,227 | 6,189 | **+46%** |
| + btrfs nodatacow | 3,509 | 5,666 | **+61%** |
| + XFS | 3,840 | 5,997 | **+56%** |

| Config | 512B SeqR | 4K SeqR | **Improvement** |
|--------|-----------|---------|-----------------|
| Block device (no FS) | 5,346 | 5,978 | **+12%** |
| + btrfs nodatacow | 5,387 | 6,061 | **+13%** |
| + XFS | 4,192 | 5,085 | **+21%** |

| Config | 512B Rnd4KW | 4K Rnd4KW | **Improvement** |
|--------|-------------|-----------|-----------------|
| Block device | 813K | 868K | +7% |
| + btrfs nodatacow | 163K | 185K | +13% |
| + XFS | 222K | 263K | +19% |

| Config | 512B Rnd4KR | 4K Rnd4KR | **Improvement** |
|--------|-------------|-----------|-----------------|
| Block device | 388K | 413K | +6% |
| + btrfs nodatacow | 245K | 262K | +7% |
| + XFS | 241K | 314K | +30% |

## Array Stack Read Overhead (dd QD=1)

| Layer | Speed | Cumulative Loss |
|-------|-------|-----------------|
| Raw NVMe partition | 3.2 GB/s | baseline (QD=1) |
| + Unraid md layer | 2.2 GB/s | -31% |
| + LUKS (512B) | 1.5 GB/s | -53% |

## Key Findings

1. **LUKS 4K sectors are the single biggest win** — +46-61% sequential write improvement over 512B
2. **btrfs CoW is expensive** — 65% write penalty vs nodatacow. Use `chattr +C` on media directories
3. **Unraid md layer** adds ~31% read overhead even without parity (custom driver, not bypassable)
4. **shfs FUSE** (/mnt/user) adds another ~50% vs direct /mnt/disk* access
5. **Without LUKS**, btrfs nodatacow/XFS/ext4 all reach ~6.3 GB/s — essentially raw NVMe speed
6. **PCIe links** confirmed Gen4 x4 (16GT/s) on all 4 drives
7. **Thermal throttle** at 82-83C controller temp (SN850X). Drives reached this during sustained benchmark + scrub overlap

## NVMe Details

- All drives: WD_BLACK SN850X HS 8000GB
- LBA format 0 (in use): 512B sectors, rp=0x2 (degraded perf)
- LBA format 1 (available): 4096B sectors, rp=0x1 (better perf)
- `nvme format -l 1` required for Phase 2 (destructive, requires data evacuation)
