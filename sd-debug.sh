#!/bin/bash
#
# sd-debug -- tightly scoped root diagnostics for the T440p SD reader (ticket #297)
#
# Subcommands (NO free-form arguments -- deliberate, so that a sudoers entry
# for this script allows nothing beyond exactly these actions):
#
#   status       device/IRQ/driver state + LnkCtl/DevCtl2, compact
#   gpio-show    show GPIO8/24 levels (GP_LVL at GPIOBASE)
#   vendor-mode  establish the vendor state: GPIO8+24 LOW, write the LTR
#                latencies (3146us) into the endpoint, LTR on (EP+RP) -- REVERSIBLE
#   restore      GPIO8+24 HIGH (coreboot boot state), LTR off
#   ltr-show     LTR ECap values + LTR enable bits of both devices
#   vendor-regs  read and decode the Realtek vendor settings (PCI cfg
#                0x724/0x814/0x747) -- the BIOS has to fill these registers!
#   vendor-cfg   write the Lenovo vendor settings live (0x724=0xAEFF9FEA,
#                0x814=0x00000060) like DxeRealtekCrcInit -- normal socket variant.
#   vendor-cfg-rev  same, but reverse-socket variant (0x724=0xBEFF9FEA,
#                0x814=0x00004060) -- in case the normal one doesn't take.
#   vendor-init  THE FULL PROOF TEST (firmware-faithful): unload the driver,
#                replay the complete DxeRealtekCrcInit sequence -- PCI cfg
#                vendor settings (with unlock 0x817) + ALL internal registers
#                incl. the previously missing PHY[0x19]=0xfe6c and -- crucially --
#                PWR_GATE_CTRL(FE75)=0xf1 + PWD_SUSPEND_EN(FE76)=0xff (card
#                power gate!). Then reload the driver -> the card should appear.
#                Insert the card BEFOREHAND and leave it in.
#   vendor-init-rev  like vendor-init, but with the ver>2 table DAT_3e0
#                (reverse socket: 0x727=0xbe, 0x814=u16 0x4060) -- for chips
#                with IC version > 2 (FE90: this device reports version 4!)
#   phy-test     (old, INCOMPLETE) writes only the vendor PHY/force registers
#                via BAR0/HAIMR (PHY[0x1e]=0x78eb, ASPM_FORCE_CTL,
#                PM_CLK_FORCE_CTL, L1SUB_CONFIG1, PETXCFG) -- without the
#                power gate. Superseded by vendor-init; kept for comparison only.
#   phy-show     read-only: current PHY/force register values
#   cd-diag      READ-ONLY: complete card-detect dump (BIPR/BIER, card
#                domain FD50..FD73 incl. CD_PAD_CTL, FPDCTL, FE5B/60/70/71,
#                FE75/76, IC version FE90, PETXCFG, PHY 0x00-0x1f)
#   cd-undo      experiment: roll back the boot-init suspects (FE75->0xf0,
#                FE76->0x00, CD_PAD_CTL->0x00, clear FPDCTL) -- check
#                BIPR/SD_EXIST after each step; volatile, a reboot restores
#                everything
#   reprobe      unload + reload the rtsx_pci driver (full re-init;
#                with debug-on the probe logs the cfg registers)
#   debug-on     kernel dynamic debug ON for rtsx/mmc (chatty log)
#   debug-off    ... OFF again
#
# Everything is volatile; a reboot restores the coreboot state.
set -euo pipefail
[[ $EUID -ne 0 ]] && { echo "root required (sudo $0 ...)" >&2; exit 1; }

EP=$(lspci -D -d 10ec:5227 | awk '{print $1}' | head -1)
[[ -z "$EP" ]] && { echo "RTS5227 not found" >&2; exit 1; }
RP=$(basename "$(readlink -f "/sys/bus/pci/devices/$EP/..")")

# --- GPIO access: GP_LVL (GPIO 0-31) lives at GPIOBASE+0x0C (I/O space).
# GPIO8 = bit 8 (= byte +0x0D bit 0), GPIO24 = bit 24 (= byte +0x0F bit 0).
# We read-modify-write ONLY the single byte in question.
gpiobase() {
	local v; v=$(setpci -s 00:1f.0 0x48.l)
	echo $(( 0x$v & 0xFFFC ))
}

gpio_py() {  # $1 = show | low | high
	python3 - "$1" "$(gpiobase)" <<'PYEOF'
import os, sys
mode, base = sys.argv[1], int(sys.argv[2])
fd = os.open("/dev/port", os.O_RDWR)
def rd(off):
    os.lseek(fd, base + off, 0); return os.read(fd, 1)[0]
def wr(off, val):
    os.lseek(fd, base + off, 0); os.write(fd, bytes([val]))
# (byte offset within GP_LVL, bit within the byte, name)
pins = [(0x0D, 0, "GPIO8"), (0x0F, 0, "GPIO24")]
for off, bit, name in pins:
    b = rd(off)
    if mode == "low":
        wr(off, b & ~(1 << bit)); b = rd(off)
    elif mode == "high":
        wr(off, b | (1 << bit)); b = rd(off)
    print(f"  {name}: {'HIGH' if b & (1 << bit) else 'LOW'}")
os.close(fd)
PYEOF
}

# --- LTR: extended capability 0x150 on the RTS5227 (verified via lspci).
# +4 = max snoop latency, +6 = max no-snoop latency. 0x1003 = 3145728 ns,
# exactly the value the Lenovo firmware uses. DevCtl2 bit 10 = LTR enable.
LTRCAP=0x150
ltr_show() {
	local s n d2e d2r
	s=$(setpci -s "$EP" $LTRCAP+4.w); n=$(setpci -s "$EP" $LTRCAP+6.w)
	d2e=$(setpci -s "$EP" CAP_EXP+0x28.w); d2r=$(setpci -s "$RP" CAP_EXP+0x28.w)
	echo "  Endpoint LTR latencies: snoop=0x$s nosnoop=0x$n (vendor: 0x1003)"
	echo "  LTR enable: Endpoint=$(( (0x$d2e>>10)&1 ))  RootPort=$(( (0x$d2r>>10)&1 ))  (vendor: 1/1)"
}

case "${1:-}" in
status)
	echo "== $EP (RTS5227) behind $RP =="
	echo "-- IRQ counters --"; awk '/rtsx/' /proc/interrupts
	echo "-- LnkCtl (ASPM) --"
	printf "  RootPort: 0x%s   Endpoint: 0x%s\n" \
		"$(setpci -s "$RP" CAP_EXP+0x10.w)" "$(setpci -s "$EP" CAP_EXP+0x10.w)"
	ltr_show
	echo "-- GPIOs --"; gpio_py show
	echo "-- mmc host --"; ls /sys/class/mmc_host/mmc0/ | grep '^mmc0:' || echo "  no card registered"
	;;
gpio-show)   gpio_py show ;;
carddetect)
	# With the driver UNLOADED, read the card-detect status directly from BAR0/BIPR.
	# SD_EXIST (bit 16) = the reader physically sees an SD card in the slot.
	echo "== Unloading driver, reading card detect (BAR0+0x14 BIPR) =="
	modprobe -r rtsx_pci_sdmmc rtsx_pci 2>&1 || true
	sleep 1
	echo on > "/sys/bus/pci/devices/$EP/power/control" 2>/dev/null || true
	EP="$EP" python3 - <<'PYEOF'
import mmap, os, struct, sys, time
ep = os.environ["EP"]
PROT = mmap.PROT_READ | mmap.PROT_WRITE
try:
    mm = mmap.mmap(os.open(f"/sys/bus/pci/devices/{ep}/resource0", os.O_RDWR), 4096, mmap.MAP_SHARED, PROT)
except OSError as e:
    print(f"  BAR0 access failed: {e}"); sys.exit(3)
def rd32(o): return struct.unpack_from("<I", mm, o)[0]
def wr32(o,v): struct.pack_into("<I", mm, o, v & 0xFFFFFFFF)
HAIMR=0x10
def reg_write(a,m,d):
    wr32(HAIMR, 0xC0000000|((a&0x3FFF)<<16)|(m<<8)|d)
    for _ in range(1024):
        if (rd32(HAIMR)&0x80000000)==0: return
# Enable card detect so SD_EXIST reflects the real pin state:
#   SD_CD_EN_ONLY in the CARD_DETECT control register; read a few times to be safe
reg_write(0xFD30, 0xFF, 0x00)   # CARD_PWR_CTL: switch nothing, just leave it well-defined
for _ in range(3):
    bipr = rd32(0x14); time.sleep(0.05)
print(f"  RTSX_BIPR (0x14) = 0x{bipr:08x}")
sd = bool(bipr & (1<<16)); ms = bool(bipr & (1<<17)); wp = bool(bipr & (1<<19))
print(f"    SD_EXIST  (bit 16): {'YES -- SD card detected in slot' if sd else 'NO -- no SD medium detected'}")
print(f"    MS_EXIST  (bit 17): {ms}")
print(f"    SD_WRITE_PROTECT (bit 19): {wp}")
PYEOF
	modprobe rtsx_pci rtsx_pci_sdmmc 2>&1
	sleep 1
	;;
vendor-mode)
	echo "== Establishing vendor state =="
	echo "-- GPIO8+24 -> LOW --";  gpio_py low
	echo "-- Writing LTR latencies 0x1003 into endpoint, LTR on (EP+RP) --"
	setpci -s "$EP" $LTRCAP+4.w=1003
	setpci -s "$EP" $LTRCAP+6.w=1003
	setpci -s "$RP" CAP_EXP+0x28.w=0400:0400
	setpci -s "$EP" CAP_EXP+0x28.w=0400:0400
	ltr_show
	echo "DONE. Now (re)insert the SD card."
	;;
restore)
	echo "-- GPIO8+24 -> HIGH (coreboot boot state) --"; gpio_py high
	setpci -s "$EP" CAP_EXP+0x28.w=0000:0400
	setpci -s "$RP" CAP_EXP+0x28.w=0000:0400
	echo "-- LTR off --"; ltr_show
	;;
ltr-show)    ltr_show ;;
vendor-regs)
	r1=$(setpci -s "$EP" 724.l); r2=$(setpci -s "$EP" 814.l); r3=$(setpci -s "$EP" 747.b)
	python3 - "$r1" "$r2" "$r3" <<'PYEOF'
import sys
r1, r2, r3 = int(sys.argv[1], 16), int(sys.argv[2], 16), int(sys.argv[3], 16)
print(f"  PCR_SETTING_REG1 (0x724) = 0x{r1:08x}")
print(f"    vendor_setting_valid : {'YES' if not (r1 & 0x1000000) else 'NO (bit 24 set)'}")
print(f"    aspm_en              : {(r1 >> 28) & 3}")
print(f"    sd30_drive_sel_1v8   : {(r1 >> 26) & 3}")
print(f"    card_drive_sel|bit   : {((r1 >> 25) & 1) << 6}")
print(f"    mmc_support (bit 4)  : {bool(r1 & 0x10)}")
print(f"  PCR_SETTING_REG2 (0x814) = 0x{r2:08x}")
print(f"    sd30_drive_sel_3v3   : {(r2 >> 5) & 3}")
print(f"    reverse_socket(B14)  : {bool(r2 & 0x4000)}")
print(f"    cd_reverse (bit 23)  : {bool(r2 & 0x800000)}")
print(f"    wp_reverse (bit 22)  : {bool(r2 & 0x400000)}")
print(f"  PCR_SETTING_REG3 (0x747) = 0x{r3:02x}")
PYEOF
	;;
vendor-cfg|vendor-cfg-rev)
	if [[ "$1" == "vendor-cfg-rev" ]]; then R1=beff9fea; R2=00004060; V="reverse-socket"
	else R1=aeff9fea; R2=00000060; V="normal"; fi
	echo "== Writing Lenovo vendor settings ($V) to $EP =="
	echo "   before: 0x724=0x$(setpci -s "$EP" 724.l)  0x814=0x$(setpci -s "$EP" 814.l)"
	setpci -s "$EP" 817.b=80          # vendor unlock (as in DxeRealtekCrcInit)
	setpci -s "$EP" 724.l=$R1
	setpci -s "$EP" 814.w=${R2:4:4}
	setpci -s "$EP" 817.b=00          # lock
	echo "   after:  0x724=0x$(setpci -s "$EP" 724.l)  0x814=0x$(setpci -s "$EP" 814.l)"
	r=$(setpci -s "$EP" 724.l)
	if [[ "${r,,}" == "$R1" ]]; then
		echo "   -> Write DID STICK. Now: sd-debug reprobe, then insert the card."
	else
		echo "   -> WARNING: value did NOT stick ($r). Register may only be writable"
		echo "      via vendor unlock -- then we need the init sequence, not just setpci."
	fi
	;;
phy-test|phy-show)
	# Pin runtime PM so BAR0 stays reachable during the test.
	echo on > "/sys/bus/pci/devices/$EP/power/control" 2>/dev/null || true
	MODE="$1" EP="$EP" python3 - <<'PYEOF'
import mmap, os, struct, sys, time
ep   = os.environ["EP"]
mode = os.environ["MODE"]
PROT = mmap.PROT_READ | mmap.PROT_WRITE
mm = None
def try_open(desc, fn):
    global mm
    if mm is not None: return
    try:
        mm = fn(); print(f"  [access] {desc}: OK")
    except OSError as e:
        print(f"  [access] {desc}: ERROR {e.errno} ({e.strerror})")
        mm = None
res0 = f"/sys/bus/pci/devices/{ep}/resource0"
try_open("sysfs resource0 (access=WRITE)",
         lambda: mmap.mmap(os.open(res0, os.O_RDWR), 4096, access=mmap.ACCESS_WRITE))
try_open("sysfs resource0 (flags+prot)",
         lambda: mmap.mmap(os.open(res0, os.O_RDWR), 4096, mmap.MAP_SHARED, PROT))
def via_devmem():
    with open(f"/sys/bus/pci/devices/{ep}/resource") as f:
        start = int(f.readline().split()[0], 16)
    return mmap.mmap(os.open("/dev/mem", os.O_RDWR | os.O_SYNC), 4096,
                     mmap.MAP_SHARED, PROT, offset=start)
try_open("/dev/mem @ BAR0 phys", via_devmem)
if mm is None:
    print("  No access path available -- please report this output.")
    sys.exit(3)
HAIMR = 0x10
def rd32(o): return struct.unpack_from("<I", mm, o)[0]
def wr32(o,v): struct.pack_into("<I", mm, o, v & 0xFFFFFFFF)
def reg_write(addr, mask, data):
    wr32(HAIMR, 0xC0000000 | ((addr & 0x3FFF)<<16) | (mask<<8) | data)
    for _ in range(1024):
        if (rd32(HAIMR) & 0x80000000) == 0: return True
    return False
def reg_read(addr):
    wr32(HAIMR, 0x80000000 | ((addr & 0x3FFF)<<16))
    for _ in range(1024):
        v = rd32(HAIMR)
        if (v & 0x80000000) == 0: return v & 0xFF
    return None
def phy_write(addr, val16):
    reg_write(0xFE3D, 0xFF, val16 & 0xFF)
    reg_write(0xFE3E, 0xFF, (val16>>8) & 0xFF)
    reg_write(0xFE3F, 0xFF, addr & 0xFF)
    reg_write(0xFE3C, 0xFF, 0x81)
    for _ in range(1024):
        r = reg_read(0xFE3C)
        if r is None or (r & 0x80)==0: break
def phy_read(addr):
    reg_write(0xFE3F, 0xFF, addr & 0xFF)
    reg_write(0xFE3C, 0xFF, 0x80)
    for _ in range(1024):
        r = reg_read(0xFE3C)
        if r is None or (r & 0x80)==0: break
    d0 = reg_read(0xFE3D); d1 = reg_read(0xFE3E)
    if d0 is None or d1 is None: return None
    return (d1<<8)|d0

# Sanity check: HAIMR must respond
probe = reg_read(0xFE57)
if probe is None:
    print("  ERROR: HAIMR does not respond (device may be suspended). Aborting.")
    sys.exit(2)

def dump(tag):
    p = phy_read(0x1e)
    print(f"  [{tag}] PHY[0x1e]={'0x%04x'%p if p is not None else '??'}  "
          f"ASPM_FORCE_CTL(FE57)=0x{reg_read(0xFE57):02x}  "
          f"PM_CLK_FORCE(FE58)=0x{reg_read(0xFE58):02x}  "
          f"L1SUB_CFG1(FE8D)=0x{reg_read(0xFE8D):02x}  "
          f"PETXCFG(FF03)=0x{reg_read(0xFF03):02x}")

print("== Current state (coreboot) ==")
dump("before")
if mode == "phy-show":
    sys.exit(0)

print("== Writing vendor sequence (DxeRealtekCrcInit) ==")
reg_write(0xFE57, 0x13, 0x10)   # ASPM_FORCE_CTL
reg_write(0xFF03, 0x80, 0x80)   # PETXCFG
reg_write(0xFE8D, 0xFF, 0x00)   # L1SUB_CONFIG1
reg_write(0xFE58, 0xFF, 0x11)   # PM_CLK_FORCE_CTL
phy_write(0x1e, 0x78eb)         # PCIe PHY tuning
dump("after")
print("\n  Vendor PHY tuning is set and will persist.")
print("  NOW (re)insert the SD card.")
PYEOF
	;;
cd-diag|cd-undo)
	# cd-diag: purely read-only dump of all card-detect-related registers.
	# cd-undo: step by step, revert the boot values newly introduced by the
	#          full-fix flash and check SD_EXIST in BIPR after each step.
	# Both run with the driver BOUND (BAR0 mmap in parallel, only short
	# HAIMR transactions); pin the device to D0 beforehand.
	echo on > "/sys/bus/pci/devices/$EP/power/control" 2>/dev/null || true
	MODE="$1" EP="$EP" python3 - <<'PYEOF'
import mmap, os, struct, sys, time
ep   = os.environ["EP"]
mode = os.environ["MODE"]
PROT = mmap.PROT_READ | mmap.PROT_WRITE
mm = None
res0 = f"/sys/bus/pci/devices/{ep}/resource0"
try:
    mm = mmap.mmap(os.open(res0, os.O_RDWR), 4096, mmap.MAP_SHARED, PROT)
except OSError:
    with open(f"/sys/bus/pci/devices/{ep}/resource") as f:
        start = int(f.readline().split()[0], 16)
    mm = mmap.mmap(os.open("/dev/mem", os.O_RDWR | os.O_SYNC), 4096,
                   mmap.MAP_SHARED, PROT, offset=start)
HAIMR = 0x10
def rd32(o): return struct.unpack_from("<I", mm, o)[0]
def wr32(o,v): struct.pack_into("<I", mm, o, v & 0xFFFFFFFF)
def reg_write(addr, mask, data):
    wr32(HAIMR, 0xC0000000 | ((addr & 0x3FFF)<<16) | (mask<<8) | data)
    for _ in range(1024):
        if (rd32(HAIMR) & 0x80000000) == 0: return True
    return False
def reg_read(addr):
    wr32(HAIMR, 0x80000000 | ((addr & 0x3FFF)<<16))
    for _ in range(1024):
        v = rd32(HAIMR)
        if (v & 0x80000000) == 0: return v & 0xFF
    return None
def phy_read(addr):
    reg_write(0xFE3F, 0xFF, addr & 0xFF)
    reg_write(0xFE3C, 0xFF, 0x80)
    for _ in range(1024):
        r = reg_read(0xFE3C)
        if r is None or (r & 0x80)==0: break
    d0 = reg_read(0xFE3D); d1 = reg_read(0xFE3E)
    if d0 is None or d1 is None: return None
    return (d1<<8)|d0

if reg_read(0xFE57) is None:
    print("  ERROR: HAIMR does not respond. Aborting."); sys.exit(2)

def bipr():
    v = rd32(0x14)
    return v, bool(v & (1<<16))

REGS = [
    (0xFC00, "FPDCTL          (function power-down)"),
    (0xFD50, "CARD_PWR_CTL"),
    (0xFD52, "CARD_SHARE_MODE"),
    (0xFD55, "CARD_OE"),
    (0xFD57, "CARD_GPIO_DIR"),
    (0xFD58, "CARD_GPIO"),
    (0xFD5C, "CARD_SELECT"),
    (0xFD69, "CARD_CLK_EN"),
    (0xFD73, "CD_PAD_CTL      (bit1=SD_CD_DISABLE bit4=FORCE_CD_SD_LOW bit6=CD_AUTO_DISABLE)"),
    (0xFE5B, "CHANGE_LINK_STATE"),
    (0xFE60, "HOST_SLEEP_STATE"),
    (0xFE70, "SDIO_CFG"),
    (0xFE71, "PM_EVENT_DEBUG"),
    (0xFE75, "PWR_GATE_CTRL   (bit0=PWR_GATE_EN bits2:1=LDO3318 00=ON)"),
    (0xFE76, "PWD_SUSPEND_EN"),
    (0xFE90, "DUMMY_REG_RESET_0 (bits3:0=IC version)"),
    (0xFF00, "AUTOLOAD_CFG0"),
    (0xFF03, "PETXCFG"),
]
def dump():
    v, sd = bipr()
    print(f"  BIPR (0x14) = 0x{v:08x}   SD_EXIST(bit16): {'YES' if sd else 'NO'}")
    print(f"  BIER (0x18) = 0x{rd32(0x18):08x}")
    for a, n in REGS:
        r = reg_read(a)
        print(f"  {n:<46s} 0x{a:04X} = " + ("??" if r is None else f"0x{r:02x}"))
    print("  PHY 0x00-0x1f:")
    for base in (0x00, 0x08, 0x10, 0x18):
        row = " ".join(
            ("....".rjust(6) if (p := phy_read(base+i)) is None else f"0x{p:04x}")
            for i in range(8))
        print(f"    0x{base:02x}: {row}")

print("== cd-diag: current state ==")
dump()
if mode == "cd-diag":
    sys.exit(0)

print("\n== cd-undo: step-by-step rollback of the new boot writes ==")
def step(desc, fn):
    fn(); time.sleep(0.3)
    v, sd = bipr()
    print(f"  {desc:<42s} -> BIPR=0x{v:08x} SD_EXIST={'YES' if sd else 'NO'}")
    return sd
if step("FE75 -> 0xf0 (PWR_GATE_EN off, old boot)",   lambda: reg_write(0xFE75,0xFF,0xF0)): sys.exit(0)
if step("FE76 -> 0x00 (PWD_SUSPEND_EN off)",          lambda: reg_write(0xFE76,0xFF,0x00)): sys.exit(0)
if step("CD_PAD_CTL -> 0x00 (CD_ENABLE, no force)",   lambda: reg_write(0xFD73,0xFF,0x00)): sys.exit(0)
if step("FPDCTL -> 0x00 (clear all power-down bits)", lambda: reg_write(0xFC00,0xFF,0x00)): sys.exit(0)
if step("CARD_CLK_EN -> 0x04 (SD clock on)",          lambda: reg_write(0xFD69,0xFF,0x04)): sys.exit(0)
print("  SD_EXIST still NO -- dump after rollback:")
dump()
PYEOF
	;;
vendor-init|vendor-init-rev)
	# Firmware-faithful full init (DxeRealtekCrcInit; vendor-init = ver<=2
	# table DAT_240, vendor-init-rev = ver>2 table DAT_3e0/reverse socket):
	#   1) unload the driver -> like before the OS boots, pin the device to D0
	#   2) PCI cfg vendor settings (unlock 0x817, 0x724..0x727, 0x80, 0x814)
	#      + root port 0x50 &= 0xbf  via the /sys config node
	#   3) internal registers via BAR0/HAIMR: ASPM_FORCE_CTL, PETXCFG,
	#      L1SUB_CONFIG1, PM_CLK_FORCE_CTL, PHY[0x1e]=0x78eb, PHY[0x19]=0xfe6c,
	#      PWD_SUSPEND_EN=0xff, PWR_GATE_CTRL=0xf1   (exactly the tables
	#      DAT_240 + DAT_580 + DAT_5e0 from the vendor DXE module)
	#   4) reload the driver -> card detect now runs with the power gate set
	VARIANT=normal; [[ "$1" == *-rev ]] && VARIANT=rev
	echo "== Unloading driver (firmware-like state, variant: $VARIANT) =="
	modprobe -r rtsx_pci_sdmmc rtsx_pci 2>&1 || true
	sleep 1
	echo on > "/sys/bus/pci/devices/$EP/power/control" 2>/dev/null || true
	EP="$EP" RP="$RP" VARIANT="$VARIANT" python3 - <<'PYEOF'
import mmap, os, struct, sys, time
ep = os.environ["EP"]; rp = os.environ["RP"]
rev = os.environ.get("VARIANT") == "rev"
PROT = mmap.PROT_READ | mmap.PROT_WRITE

# ---- PCI config access (extended range up to 0xfff via sysfs) ----
def cfg_open(bdf): return os.open(f"/sys/bus/pci/devices/{bdf}/config", os.O_RDWR)
epc = cfg_open(ep); rpc = cfg_open(rp)
def c_r8(fd,o): os.lseek(fd,o,0); return os.read(fd,1)[0]
def c_w8(fd,o,v): os.lseek(fd,o,0); os.write(fd,bytes([v & 0xff]))

# ---- BAR0/HAIMR access (internal registers) ----
mm = None
def try_open(desc, fn):
    global mm
    if mm is not None: return
    try: mm = fn(); print(f"  [BAR0] {desc}: OK")
    except OSError as e: print(f"  [BAR0] {desc}: ERROR {e.errno} ({e.strerror})"); mm=None
res0 = f"/sys/bus/pci/devices/{ep}/resource0"
try_open("sysfs resource0", lambda: mmap.mmap(os.open(res0, os.O_RDWR), 4096, mmap.MAP_SHARED, PROT))
def via_devmem():
    with open(f"/sys/bus/pci/devices/{ep}/resource") as f:
        start = int(f.readline().split()[0], 16)
    return mmap.mmap(os.open("/dev/mem", os.O_RDWR | os.O_SYNC), 4096, mmap.MAP_SHARED, PROT, offset=start)
try_open("/dev/mem @ BAR0 phys", via_devmem)
if mm is None:
    print("  No BAR0 access -- aborting."); sys.exit(3)

HAIMR = 0x10
def rd32(o): return struct.unpack_from("<I", mm, o)[0]
def wr32(o,v): struct.pack_into("<I", mm, o, v & 0xFFFFFFFF)
def reg_write(addr, mask, data):
    wr32(HAIMR, 0xC0000000 | ((addr & 0x3FFF)<<16) | (mask<<8) | data)
    for _ in range(1024):
        if (rd32(HAIMR) & 0x80000000) == 0: return True
    return False
def reg_read(addr):
    wr32(HAIMR, 0x80000000 | ((addr & 0x3FFF)<<16))
    for _ in range(1024):
        v = rd32(HAIMR)
        if (v & 0x80000000) == 0: return v & 0xFF
    return None
def phy_write(addr, val16):
    reg_write(0xFE3D, 0xFF, val16 & 0xFF)
    reg_write(0xFE3E, 0xFF, (val16>>8) & 0xFF)
    reg_write(0xFE3F, 0xFF, addr & 0xFF)
    reg_write(0xFE3C, 0xFF, 0x81)
    for _ in range(1024):
        r = reg_read(0xFE3C)
        if r is None or (r & 0x80)==0: break
def phy_read(addr):
    reg_write(0xFE3F, 0xFF, addr & 0xFF)
    reg_write(0xFE3C, 0xFF, 0x80)
    for _ in range(1024):
        r = reg_read(0xFE3C)
        if r is None or (r & 0x80)==0: break
    d0 = reg_read(0xFE3D); d1 = reg_read(0xFE3E)
    if d0 is None or d1 is None: return None
    return (d1<<8)|d0

if reg_read(0xFE57) is None:
    print("  ERROR: HAIMR does not respond (device suspended?). Aborting."); sys.exit(2)

def dump(tag):
    def rr(a):
        v=reg_read(a); return '??' if v is None else '0x%02x'%v
    p1=phy_read(0x1e); p9=phy_read(0x19)
    print(f"  [{tag}] PHY1e={'0x%04x'%p1 if p1 is not None else '??'} "
          f"PHY19={'0x%04x'%p9 if p9 is not None else '??'} "
          f"PWR_GATE(FE75)={rr(0xFE75)} PWD_SUSP(FE76)={rr(0xFE76)} "
          f"ASPM_FC(FE57)={rr(0xFE57)} PETXCFG(FF03)={rr(0xFF03)}")
    print(f"        cfg 0x724={c_r8(epc,0x724):#04x}..{c_r8(epc,0x727):#04x} "
          f"0x814={c_r8(epc,0x815):02x}{c_r8(epc,0x814):02x} "
          f"0x80={c_r8(epc,0x80):#04x} RP0x50={c_r8(rpc,0x50):#04x}")

print("== Current state (coreboot, driver unloaded) ==")
dump("before")

print(f"== (A) Writing PCI cfg vendor settings ({'DAT_3e0/reverse' if rev else 'DAT_240/normal'}) ==")
c_w8(epc, 0x817, 0x80)              # unlock vendor cfg writes
for off,val in ((0x724,0xea),(0x725,0x9f),(0x726,0xff),(0x727,0xbe if rev else 0xae)):
    c_w8(epc, off, val)
c_w8(rpc, 0x50, c_r8(rpc,0x50) & 0xbf)   # root port: clear the common-clock-cfg bit
c_w8(epc, 0x80, c_r8(epc,0x80) & 0xbf)   # endpoint: same
c_w8(epc, 0x814, 0x60)
c_w8(epc, 0x815, 0x40 if rev else 0x00)  # in DAT_3e0, 0x814 is a u16 (0x4060)
c_w8(epc, 0x817, 0x00)              # lock

print("== (B) Internal registers (HAIMR) -- incl. power gate ==")
reg_write(0xFE57, 0x13, 0x10)      # ASPM_FORCE_CTL
reg_write(0xFF03, 0x80, 0x80)      # PETXCFG
reg_write(0xFE8D, 0xFF, 0x00)      # L1SUB_CONFIG1
reg_write(0xFE58, 0xFF, 0x11)      # PM_CLK_FORCE_CTL
phy_write(0x1e, 0x78eb)            # PCIe PHY (DAT_240)
phy_write(0x19, 0xfe6c)            # PCIe PHY (DAT_580)
reg_write(0xFE76, 0xFF, 0xFF)      # PWD_SUSPEND_EN (DAT_5e0)
reg_write(0xFE75, 0xFF, 0xF1)      # PWR_GATE_CTRL  (DAT_5e0) <- card power!

dump("after")
print("  Full vendor init applied.")
PYEOF
	echo "== Reloading driver -> card detect =="
	modprobe rtsx_pci && modprobe rtsx_pci_sdmmc
	sleep 3
	echo "-- mmc host --"; ls /sys/class/mmc_host/mmc0/ 2>/dev/null | grep '^mmc0:' \
		&& echo "  ===> CARD REGISTERED <===" || echo "  (no card yet)"
	ls -l /dev/mmcblk* 2>/dev/null || true
	;;
reprobe)
	echo "== Fully reloading rtsx_pci =="
	modprobe -r rtsx_pci_sdmmc rtsx_pci 2>&1 || true
	sleep 1
	modprobe rtsx_pci && modprobe rtsx_pci_sdmmc
	sleep 2
	echo "reloaded; see journalctl -k for the probe log"
	;;
debug-on)
	mount | grep -q debugfs || mount -t debugfs none /sys/kernel/debug
	for m in rtsx_pci rtsx_pci_sdmmc mmc_core mmc_block; do
		echo "module $m +p" > /sys/kernel/debug/dynamic_debug/control 2>/dev/null || true
	done
	echo "dynamic debug ON (rtsx_pci, rtsx_pci_sdmmc, mmc_core, mmc_block)"
	;;
debug-off)
	for m in rtsx_pci rtsx_pci_sdmmc mmc_core mmc_block; do
		echo "module $m -p" > /sys/kernel/debug/dynamic_debug/control 2>/dev/null || true
	done
	echo "dynamic debug OFF"
	;;
*)
	grep '^#   ' "$0" | sed 's/^#   //'
	exit 1
	;;
esac
