# How the RTS5227 fix works

A detailed walkthrough of why the ThinkPad T440p SD card reader was dead under
coreboot, and how the fix wakes it up. See [README.md](README.md) for the short
version.

> **Copyright note.** This document contains **no Lenovo code or binaries**. The
> vendor DXE module `DxeRealtekCrcInit` was analyzed locally; only the *derived
> register values* and a description of the init sequence are published here.
> The coreboot driver shown below is original work under GPL-2.0.

---

## Contents

1. [The symptom](#1-the-symptom)
2. [The hardware chain](#2-the-hardware-chain)
3. [Root cause: coreboot skipped the vendor init](#3-root-cause)
4. [How the sequence was recovered](#4-how-the-sequence-was-recovered)
5. [The HAIMR window](#5-the-haimr-window)
6. [The decoded init sequence](#6-the-decoded-init-sequence)
7. [The chip-version gotcha: reverse socket](#7-the-chip-version-gotcha)
8. [The PCIe PHY tunings](#8-the-pcie-phy-tunings)
9. [What the driver does](#9-what-the-driver-does)
10. [The second bug: LTR](#10-the-second-bug-ltr)
11. [Verifying on your own T440p](#11-verifying-on-your-own-t440p)
12. [In one sentence](#12-in-one-sentence)

---

## 1. The symptom

Under the stock Lenovo UEFI the reader works perfectly. Under coreboot the device
shows up on the PCIe bus, but **every** SD command times out. The in-kernel Linux
`rtsx_pci` driver reports, forever:

```text
rtsx_pci 0000:02:00.0: rtsx_pci_send_cmd error -110
rtsx_pci 0000:02:00.0: rtsx_pci_send_cmd error -110
mmc0: error -110 whilst initialising SD card
```

`-110` is `-ETIMEDOUT`. The device is visible (`lspci` shows `02:00.0`) but
answers nothing. An inserted card is never detected — `SD_EXIST` never asserts.

```text
  lspci -nn  →  02:00.0 Realtek RTS5227 PCI Express Card Reader [10ec:5227]
  Device present.   Card in.   →   nothing.   →   -110, -110, -110 ...
```

The central question: why does the same piece of silicon work under the Lenovo
UEFI but not under coreboot?

---

## 2. The hardware chain

```text
┌──────────────────────────────────────────────────────────────────┐
│ ThinkPad T440p                                                     │
│                                                                    │
│   ┌──────────────┐                                                 │
│   │ Haswell CPU  │                                                 │
│   └──────┬───────┘                                                 │
│          │  DMI 2.0                                                │
│   ┌──────┴────────────────────────────────┐                       │
│   │ PCH  "Lynx Point-H"  (QM87)            │                       │
│   │                                        │                       │
│   │   PCIe root port  00:1c.0  ────────────┼───┐                   │
│   └────────────────────────────────────────┘   │ PCIe x1          │
│                                                 │                  │
│                            ┌────────────────────┴─────────────┐    │
│                            │ Realtek RTS5227   02:00.0         │    │
│                            │ PCI-ID 10ec:5227                  │    │
│                            │                                   │    │
│                            │   ┌───────────────────────────┐   │    │
│                            │   │ internal registers (HAIMR)│   │    │
│                            │   │ PCIe PHY                  │   │    │
│                            │   │ card power path           │   │    │
│                            │   └───────────────────────────┘   │    │
│                            └────────────────┬──────────────────┘    │
│                                             │ SD bus  CMD/CLK/DAT0-3 │
│                                      ┌──────┴───────┐                │
│                                      │   SD slot    │                │
│                                      └──────────────┘                │
└──────────────────────────────────────────────────────────────────┘
```

The three blocks **inside** the RTS5227 matter: an internal register file
(reached through the HAIMR window), the **PCIe PHY** (the analog link to the root
port), and the **card power path** (gates the supply to the slot). The vendor
firmware configures exactly these three — coreboot did not.

---

## 3. Root cause

The Linux `rtsx_pci` driver **relies on the firmware** to have brought the chip
up. It writes no vendor settings itself; it only reads them back. The Lenovo UEFI
does that job in a dedicated DXE module (`DxeRealtekCrcInit`) that runs after PCIe
enumeration. coreboot did not know about it and left the chip uninitialized.

```text
   BEFORE  (coreboot, no fix)             AFTER  (with the driver)
   ─────────────────────────────         ─────────────────────────────
   coreboot boots                         coreboot boots
     │  PCIe enumerated       OK            │  PCIe enumerated       OK
     │                                      │  .init hook runs the
     │   ✗  NO chip init                    │  vendor sequence    ◀── FIX
     ▼                                      ▼
   Linux rtsx_pci loads                   Linux rtsx_pci loads
     │  "firmware surely did                │  finds everything ready
     │   the init" → it did NOT             ▼
     ▼                                    mmc0: new SDXC card
   SD command → no response                 (detected, 0 errors)
     ▼
   FAIL: rtsx_pci_send_cmd -110
```

The fix in principle: reconstruct the sequence the vendor module performs and
replay it from a coreboot driver's `.init` phase.

---

## 4. How the sequence was recovered

The vendor DXE module was analyzed **locally** on the owner's own machine. Two
independent results were combined: the **control flow** (which step runs under
which condition) and the **raw data tables** the module walks (which register
gets which value). A small Python decoder reads those tables straight out of the
module's data section.

```text
  own T440p BIOS dump (flashrom/SPI)
            │  UEFIExtract
            ▼
  DxeRealtekCrcInit  ── analyzed locally ──┐
            │                              │
   control flow                      data tables
   (version branch,                  (addr / width / AND / OR / wait
    register order)                   tuples)
            └──────────────┬───────────────┘
                           ▼
              derived init sequence  (register values only)
                           ▼
              src/drivers/realtek/rts5227.c   (original GPL-2.0 code)
```

> No vendor code is reproduced here — only the resulting register values, which
> are facts about the hardware, plus the original coreboot driver.

---

## 5. The HAIMR window

HAIMR = *Host Access Internal Memory Register*. It is the gateway to the chip's
internal registers (`0xFExx`, `0xFFxx`). It lives at **BAR0 + 0x10** (MMIO, as
used by the coreboot driver). It is a single 32-bit window:

```text
HAIMR — 32-bit layout

  Bit   31    30        29 ─────────── 16     15 ──── 8     7 ──── 0
       ┌─────┬─────┬─────────────────────┬─────────────┬─────────────┐
       │  S  │ WR  │  internal address   │    mask     │    data     │
       │busy │ dir │     (14 bit)        │ (write-en)  │   (write)   │
       └─────┴─────┴─────────────────────┴─────────────┴─────────────┘
         │     │
         │     └─ 1 = write, 0 = read
         └─────── 1 = start/busy; the chip clears it when done

  Write:   write32( 0xC0000000 | (addr<<16) | (mask<<8) | data )
                     └ S=1, WR=1
  Read:    write32( 0x80000000 | (addr<<16) )
                     └ S=1, WR=0      → then bits 7:0 = the value
  Wait:    poll until (read32() & 0x80000000) == 0      (busy bit clear)
```

A masked write `(reg & ~mask) | (data & mask)` becomes a single 32-bit write —
the hardware does the read-modify-write internally. Example `0xFE571310`:

```text
   0xFE57 1310
     │     │ └─ data = 0x10
     │     └─── mask = 0x13
     └───────── addr = 0xFE57   (ASPM_FORCE_CTL)
   ⇒ set the bits in mask 0x13 of register 0xFE57 to value 0x10
```

---

## 6. The decoded init sequence

Decoded register values for the boot path, **IC version > 2** (the table the
T440p selects). These are derived facts, free to publish.

### Phase A — PCI config space (vendor settings)

| # | Register | Width | AND | OR | Meaning |
|---|----------|:-----:|:---:|:---:|---------|
| 0 | cfg `0x817` | u8 | — | `0x80` | **unlock** vendor cfg |
| 1 | cfg `0x724` | u8 | — | `0xEA` | PCR_SETTING_REG1, byte 0 |
| 2 | cfg `0x725` | u8 | — | `0x9F` | … byte 1 |
| 3 | cfg `0x726` | u8 | — | `0xFF` | … byte 2 |
| 4 | cfg `0x727` | u8 | — | `0xBE` | … byte 3 → **`0xBEFF9FEA`** |
| 5 | cfg `0x50` (root port) | u8 | `0xBF` | — | clear common-clock bit (6) |
| 6 | cfg `0x80` (endpoint) | u8 | `0xBF` | — | clear common-clock bit (6) |
| 7 | cfg `0x814` | **u16** | — | `0x4060` | PCR_SETTING_REG2 (**bit 14 = reverse socket**) |
| 8 | cfg `0x817` | u8 | — | `0x00` | **lock** vendor cfg |

### Phase B — internal registers via HAIMR (`wait` = busy-poll)

| int. reg | mask | data | Name | Function |
|----------|:----:|:----:|------|----------|
| `0xFE57` | `0x13` | `0x10` | ASPM_FORCE_CTL | force ASPM |
| `0xFF03` | `0x80` | `0x80` | PETXCFG | PCIe TX config |
| `0xFE8D` | `0xFF` | `0x00` | L1SUB_CONFIG1 | L1 substates off |
| `0xFE58` | `0xFF` | `0x11` | PM_CLK_FORCE_CTL | force clock |
| PHY `0x1E` | — | `0x78EB` | PHY_FLD4 | PCIe PHY tuning |
| PHY `0x19` | — | `0xFE6C` | PHY_REV | PCIe PHY tuning |
| `0xFE76` | `0xFF` | `0xFF` | PWD_SUSPEND_EN | suspend power-down |
| `0xFE75` | `0xFF` | `0xF1` | PWR_GATE_CTRL | **card power gate ON** |

The last two writes gate the supply to the slot — without them the reader stays
mute, which is exactly the `-110` symptom.

> **Counter-check, IC version ≤ 2:** identical, **except** `0x727`=`0xAE`
> (→ `0xAEFF9FEA`) and `0x814` as **u8** `0x60` instead of u16 `0x4060`. Those two
> bytes decide between success and "dead card".

---

## 7. The chip-version gotcha

The only genuinely hard part was the **version-dependent branch**. The correct
values depend on the chip revision, read from internal register `0xFE90`
(`DUMMY_REG_RESET_0`), bits 3:0:

```text
              read IC version  (internal reg 0xFE90, bits 3:0)
                              │
              ┌───────────────┴────────────────┐
         version ≤ 2                       version > 2     ◀── T440p reports 4
              │                                 │
       "normal socket"                   "reverse socket"
       0x724..727 = 0xAEFF9FEA           0x724..727 = 0xBEFF9FEA
       0x814      = 0x60   (u8)          0x814      = 0x4060 (u16, bit14=reverse!)
              │                                 │
   ✗ wrong for the T440p →             ✓ correct → reader works
     card detect stays dead
     (SD_EXIST never asserts)
```

The difference is two bits:

```text
   0x724 tuple (PCR_SETTING_REG1, little-endian):
     ver≤2:  EA 9F FF AE  →  0xAEFF9FEA      1010 1110  (byte 3 = 0xAE)
     ver>2:  EA 9F FF BE  →  0xBEFF9FEA      1011 1110  (byte 3 = 0xBE)
                                                  ▲ bit 4 set

   0x814 (PCR_SETTING_REG2):
     ver≤2:  0x0060        0000 0000 0110 0000
     ver>2:  0x4060        0100 0000 0110 0000
                             ▲ bit 14 = 0x4000 = "reverse socket"
```

**"reverse socket" is not an invented term** — it is in the Linux kernel:

```c
/* include/linux/rtsx_pci.h */
#define PCR_SETTING_REG2     0x814
#define PCR_REVERSE_SOCKET   (1 << 1)
/* rtsx_pci reads bit 14 of 0x814 back via rtsx_reg_check_reverse_socket() */
```

The kernel only **reads** this flag back — the firmware must set it. That was the
gap. In practice the "normal" table was flashed first → card **not detected at
all**. Only after reading `0xFE90` (= **4**) and testing the "reverse" table at
runtime did the reader come alive immediately.

---

## 8. The PCIe PHY tunings

The two PHY values `0x78EB` (PHY `0x1E`) and `0xFE6C` (PHY `0x19`) are not magic;
they are sums of named bitfields from the Linux header. The driver therefore
writes them as **named bits**, not magic numbers:

```text
  PHY_FLD4 (0x1E) = 0x78EB
    0x4000 FLDEN_SEL  0x2000 REQ_REF  0x1000 RXAMP_OFF  0x0800 REQ_ADDA
    0x00E0 BER_COUNT  0x000A BER_TIMER 0x0001 BER_CHK_EN
    ───────────────────────────────────────────────────────────────────
    0x4000+0x2000+0x1000+0x0800 + 0x00E0+0x000A+0x0001 = 0x78EB ✓

  PHY_REV (0x19) = 0xFE6C
    0xE000 RESV  0x1000 RXIDLE_LATCHED  0x0800 P1_EN  0x0400 RXIDLE_EN
    0x0200 CLKREQ_TX_EN  0x0040 CLKREQ_DT_1_0  0x0020 STOP_CLKRD
    0x0008 RX_PWST  0x0004 STOP_CLKWR
    ───────────────────────────────────────────────────────────────────
    = 0xFE6C ✓
```

That the values land exactly on the kernel-documented fields is an independent
confirmation that the sequence was reconstructed correctly.

---

## 9. What the driver does

`src/drivers/realtek/rts5227.c` (hardware-relevant excerpt). Original GPL-2.0.

```c
/* HAIMR: window into the chip's internal register file (BAR0 + 0x10).
 * Bit 31 starts/"busy" (self-clearing); bit 30 = direction (1 = write). */
#define RTSX_HAIMR          0x10
#define  HAIMR_WRITE_START  0xc0000000   /* bit31 start | bit30 write */
#define  HAIMR_READ_START   0x80000000   /* bit31 start (read)        */
#define  HAIMR_BUSY         0x80000000   /* bit31: set while busy     */

static int rtsx_wait_haimr(uintptr_t bar)
{
    for (unsigned int i = 0; i < HAIMR_POLL_MAX; i++)
        if (!(read32p(bar + RTSX_HAIMR) & HAIMR_BUSY))
            return 0;
    return -1;
}

static int rtsx_write_masked(uintptr_t bar, u16 addr, u8 mask, u8 data)
{
    const u32 val = (addr & 0x3fff) << 16 | mask << 8 | data;
    write32p(bar + RTSX_HAIMR, HAIMR_WRITE_START | val);
    return rtsx_wait_haimr(bar);
}

/* Vendor settings, bracketed by the write-enable in 0x817 (without it the writes
 * are silently ignored). new_revision = (IC version > 2). */
static void rts5227_vendor_settings(struct device *dev, bool new_revision)
{
    pci_write_config8 (dev, PCR_SETTING_LOCK, PCR_UNLOCK);       /* 0x817 = 0x80 */
    pci_write_config32(dev, PCR_SETTING_REG1,
                       new_revision ? 0xbeff9fea : 0xaeff9fea);  /* 0x724        */
    disable_pcie_ccc(dev);                       /* common-clock at endpoint     */
    if (dev->upstream && dev->upstream->dev)
        disable_pcie_ccc(dev->upstream->dev);    /* … and at the root port       */
    /* REG2 bit 14 (0x4000) is the reverse-socket flag the kernel reads back. */
    if (new_revision)
        pci_write_config16(dev, PCR_SETTING_REG2, 0x4060);
    else
        pci_write_config8 (dev, PCR_SETTING_REG2, 0x60);
    pci_write_config8 (dev, PCR_SETTING_LOCK, 0x00);             /* lock again   */
}

static void rts5227_init(struct device *dev)
{
    struct resource *res = probe_resource(dev, PCI_BASE_ADDRESS_0);
    if (!res) {
        printk(BIOS_WARNING, "RTS5227: BAR0 unassigned, skipping init\n");
        return;
    }
    const uintptr_t bar = (uintptr_t)res->base;

    /* The vendor firmware uses a different value set for IC version > 2. */
    const u8 ic_version = rtsx_read(bar, DUMMY_REG_RESET_0) & 0x0f;
    printk(BIOS_INFO, "RTS5227: IC version %u\n", ic_version);

    rts5227_vendor_settings(dev, ic_version > 2);

    /* clock/ASPM force controls */
    rtsx_write_masked(bar, ASPM_FORCE_CTL, 0x13, 0x10);
    rtsx_write_masked(bar, PETXCFG,        0x80, 0x80);
    rtsx_write       (bar, L1SUB_CONFIG1,  0x00);
    rtsx_write       (bar, PM_CLK_FORCE_CTL, 0x11);

    /* PCIe PHY tunings (named bits, values from the Linux header) */
    rtsx_write_phy(bar, PHY_FLD4, PHY_FLD4_FLDEN_SEL | PHY_FLD4_REQ_REF | ...);
    rtsx_write_phy(bar, PHY_REV,  PHY_REV_RESV | PHY_REV_RXIDLE_LATCHED | ...);

    /* decisive for the dead-card symptom: gate the card power path */
    rtsx_write(bar, PWD_SUSPEND_EN, 0xff);     /* 0xFE76 */
    rtsx_write(bar, PWR_GATE_CTRL,  0xf1);     /* 0xFE75 */

    printk(BIOS_DEBUG, "RTS5227: PHY[0x%02x] = 0x%04x\n",
           PHY_FLD4, rtsx_read_phy(bar, PHY_FLD4));
}
```

The driver binds to PCI-ID `10ec:5227` (and `5229`, same family) and is enabled
per mainboard with `select DRIVERS_REALTEK_RTS5227`.

---

## 10. The second bug: LTR

While verifying, a **second, independent** coreboot bug surfaced: the Lynx Point
root ports enable **LTR** (Latency Tolerance Reporting), but the corresponding
maximum latencies were only provided on Wildcat Point. On Lynx Point they stayed
at **0 ns**, pushing devices too aggressively into deep power states.

```text
   root port enables LTR ─────► endpoint reports latency tolerance
                                        │
                coreboot provides max latency?
                Wildcat Point:  yes  →  ok
                Lynx Point:     0 ns →  too aggressive
```

Fix in `src/southbridge/intel/lynxpoint/pcie.c`: provide the same
`pcie_get_ltr_max_latencies()` values for LPT as well. Separate patch (CB:93437),
because it is independent of the driver.

---

## 11. Verifying on your own T440p

coreboot console (with the driver):

```text
RTS5227: IC version 4
RTS5227: PHY[0x1e] = 0x78eb
```

Linux, before → after:

```text
  BEFORE: rtsx_pci 0000:02:00.0: rtsx_pci_send_cmd error -110
          mmc0: error -110 whilst initialising SD card

  AFTER:  mmc0: new SDXC card at address aaaa
          mmcblk0: mmc0:aaaa SC256 238 GiB
          mmcblk0: p1
```

**Proof without flashing.** To check the sequence without burning a new ROM,
replay it at runtime through the HAIMR window with `sudo ./sd-debug.sh
vendor-init-rev`, then re-insert the card — `mmc0` appears immediately. That is
how the "reverse" variant was confirmed as the correct one before flashing.

**GPIO counter-check.** A suspicion that GPIO8/24 had to be driven was disproved
by live measurement: the levels never change and the reader works at SDR104 even
with the GPIOs high — they are not involved for this reader.

---

## 12. In one sentence

```text
  ┌────────────────────────────────────────────────────────────────┐
  │  The reader was never broken — coreboot just never said         │
  │  "good morning" to it.                                           │
  │                                                                  │
  │  The wake-up sequence was recovered from the vendor firmware     │
  │  (including the tricky version-dependent "reverse socket"        │
  │  branch) and reimplemented as a small coreboot driver.           │
  └────────────────────────────────────────────────────────────────┘
```

**The three decisive findings:**

1. The Linux driver does **not** initialize the chip itself — it relies on
   firmware. coreboot has to perform the vendor sequence.
2. The values are **version-dependent**: the T440p (IC version 4) needs the
   "reverse socket" table; with the older values the card stays dead.
3. The **power path** (`0xFE76`/`0xFE75`) is what actually clears the `-110`
   timeouts.
