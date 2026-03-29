# NVMe Optimizer — AI Context

## Target System
- **Server:** CarthageNAS (root@carthagenas.local via SSH)
- **OS:** Unraid 6.12.54 (Slackware-based, kernel 6.12.54)
- **CPU:** Intel Core Ultra 9 285HX (24 cores, up to 7GHz, VAES-AVX2)
- **RAM:** 128GB
- **Storage:** 4x WD SN850X 8TB NVMe (PCIe Gen4 x4, rated 7.2 GB/s)

## Disk Mapping
| Unraid Slot | NVMe Device | PCIe Address | Serial |
|-------------|-------------|--------------|--------|
| disk1 | nvme3n1 | 0000:81:00.0 | 243707800536 |
| disk2 | nvme2n1 | 0000:af:00.0 | 254268800499 |
| disk3 | nvme1n1 | 0000:ab:00.0 | 243707800543 |
| disk4 | nvme0n1 | 0000:01:00.0 | 243707801226 |

## Storage Stack
```
Application → shfs FUSE (/mnt/user) → btrfs → LUKS (dm-crypt) → Unraid md → NVMe
                                                  ↑
                                          This is what we optimize
```

## LUKS Key Management
- Array drives use a shared keyfile fetched from GitHub (private repo)
- Fetch: `bash /boot/custom/bin/fetch_key` → creates `/root/keyfile`
- Delete: `bash /boot/custom/bin/delete_key` → removes `/root/keyfile`
- Keyfile is 4096 bytes, used with `--key-file /root/keyfile`
- External HDD (6FG2699L) uses a DIFFERENT key managed by Unassigned Devices plugin

## LUKS Details (current)
- All disks: LUKS2, `aes-xts-plain64`, 512-byte sectors (being upgraded to 4096)
- Perf flags: `allow-discards submit-from-crypt-cpus no-read-workqueue no-write-workqueue`
- Active device names: `md1p1`, `md2p1`, `md3p1`, `md4p1`

## Unraid md Layer
- Unraid uses a custom `md` driver (not standard Linux md/mdadm)
- Even without parity, the md layer adds ~31% read overhead
- Controlled via `mdcmd` and `/boot/config/disk.cfg` settings
- Device names: `/dev/md1p1` etc. (major 9)

## mergerfs
- Uses `getfattr`/`setfattr`, NOT `xattr` (command not available on Unraid)
- Runtime branch management: `setfattr -n user.mergerfs.branches -v "+>/path" /pool/.mergerfs`
- Pool control file: `/mnt/disks/borg-cold/.mergerfs`

## FAT32 Boot Drive
- `/boot/config/` is on a FAT32 USB flash drive
- `chmod +x` does NOT persist — always invoke scripts with `bash /path/to/script`
- All custom scripts live under `/boot/config/custom-scripts/` or `/boot/config/plugins/`

## File Locations on Server
- Phase 1 script: `/boot/config/custom-scripts/phase1-luks-4k-reencrypt.sh`
- Phase 2 script: `/boot/config/custom-scripts/rolling-reformat.sh`
- Borg-cold watchdog: `/boot/config/plugins/borg-cold/`
- State files: `/boot/config/custom-scripts/luks-4k-state`, `reformat-state`
- Logs: `/var/log/luks-4k-reencrypt.log`, `/var/log/borg-cold-watchdog.log`
