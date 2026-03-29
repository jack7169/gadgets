# Gadgets Repo — AI Context

## Structure
- Each gadget lives in a category directory (e.g., `unraid/`, `docker/`, `network/`)
- Each gadget has its own `README.md` (human) and optionally `CLAUDE.md` (AI context)
- Scripts should be self-contained with embedded documentation
- Include benchmark data and verification steps where applicable

## Conventions
- Shell scripts use `#!/bin/bash` with `set -o pipefail`
- Scripts that modify system state must be resumable (state file tracking)
- All destructive operations require explicit flags (`--all`, `--disk N`) — no default "do everything"
- Logs go to `/var/log/` on target systems
- Unraid scripts persist on `/boot/config/` (FAT32 USB boot drive — `chmod` doesn't work, invoke with `bash`)
- Prefer `getfattr`/`setfattr` over `xattr` (Unraid/Slackware doesn't ship `xattr`)

## Adding a New Gadget
1. Create `<category>/<gadget-name>/` directory
2. Add `README.md` with: problem, environment, usage, verification
3. Add scripts
4. Update root `README.md` index table
