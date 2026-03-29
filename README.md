# Gadgets

Scripts and tools built to solve real problems. Each gadget includes context on what problem it solves, the environment it was built for, and benchmark data where applicable.

## Index

| Gadget | Category | Description |
|--------|----------|-------------|
| [nvme-optimizer](unraid/nvme-optimizer/) | Unraid | LUKS 4K sector reencrypt, rolling NVMe reformat, USB hotplug watchdog for borg-cold storage |

## Structure

```
gadgets/
├── README.md           # This file
├── CLAUDE.md           # AI context for working on this repo
└── <category>/
    └── <gadget>/
        ├── README.md   # What it does, why, how to use it
        ├── CLAUDE.md   # AI context (optional)
        └── ...         # Scripts, configs, benchmarks
```

Each gadget is self-contained. Read its README for usage instructions.
