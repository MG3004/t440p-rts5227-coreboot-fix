# t440p-rts5227 — Fixing the ThinkPad T440p SD card reader under coreboot

Tooling and write-up for solving [coreboot ticket #297](https://ticket.coreboot.org/issues/297):
the Realtek RTS5227 PCIe SD card reader on the ThinkPad T440p does not work under coreboot
(`rtsx_pci_send_cmd error -110` on every command).

> **Copyright note:** This repo contains **no Lenovo code or binaries**. The vendor DXE module
> `DxeRealtekCrcInit` was analyzed locally; only the derived register values and a description
> of the init sequence are published here.

## Root cause

The Lenovo UEFI firmware runs a DXE module after PCIe enumeration that initializes the reader.
coreboot omitted it entirely. The sequence:

| Step | Registers | Values |
|------|-----------|--------|
| Unlock vendor cfg | cfg `0x817` | `0x80` (lock again with `0x00` at the end) |
| Vendor setting 1 | cfg `0x724` (dword) | IC ver ≤ 2: `0xAEFF9FEA` · IC ver > 2: `0xBEFF9FEA` |
| Link ctl bits | cfg `0x80` (EP), `0x50` (root port) | clear bit 6 |
| Vendor setting 2 | cfg `0x814` | ver ≤ 2: byte `0x60` · ver > 2: word `0x4060` (bit 14 = reverse socket) |
| Force controls (HAIMR) | `0xFE57`, `0xFF03`, `0xFE8D`, `0xFE58` | mask 0x13/data 0x10 · mask 0x80/data 0x80 · 0x00 · 0x11 |
| PCIe PHY | PHY `0x1E`, `0x19` | `0x78EB`, `0xFE6C` |
| Power path | `0xFE76`, `0xFE75` | `0xFF`, `0xF1` |

The IC version is read from `DUMMY_REG_RESET_0` (`0xFE90`) bits 3:0. **The T440p reader reports
version 4** → the reverse-socket table is mandatory; with the ver≤2 values even card detect is dead
(SD_EXIST never asserts).

HAIMR = "Host Access Internal Memory Register" window at BAR0 + `0x10`:
write `0xC0000000 | addr<<16 | mask<<8 | data`, read `0x80000000 | addr<<16`, poll bit 31.

A secondary coreboot bug was fixed too: LTR is enabled in the root ports, but LTR max latencies
were only provided on Wildcat Point, leaving Lynx Point endpoints at 0 ns.

## Contents

- `patches/` — the coreboot patches (also on Gerrit, see below)
- `sd-debug.sh` — diagnostic/runtime-test tool (root): `cd-diag` register dump, `vendor-init` /
  `vendor-init-rev` (replays the full vendor sequence at runtime — the proof-of-fix without
  flashing), `vendor-cfg(-rev)`, `phy-show`, `reprobe`, `debug-on/off`
- `ghidra/parse_tables.py` — decodes the init tables from the vendor module's data section
  (run against your own firmware dump; the module itself is not included)

## coreboot patches (Gerrit)

- [CB:93436](https://review.coreboot.org/c/coreboot/+/93436) `drivers/realtek: Add RTS5227 card reader init for ThinkPad T440p`
- [CB:93437](https://review.coreboot.org/c/coreboot/+/93437) `sb/intel/lynxpoint: Provide LTR max latencies on LPT as well`

## Verifying on your own T440p

1. Boot a coreboot build with the driver, insert a card.
2. coreboot console should log `RTS5227: IC version 4 -> reverse socket table`.
3. `journalctl -k | grep -E 'mmc|rtsx'` → `mmc0: new ... card`, no `-110` errors.

Or without flashing: run `sudo ./sd-debug.sh vendor-init-rev` and re-insert the card.
