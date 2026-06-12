#!/bin/bash
#
# sd-debug -- eng begrenzte root-Diagnose fuer den T440p SD-Leser (Ticket #297)
#
# Subkommandos (KEINE freien Argumente -- bewusst, damit eine sudoers-Freigabe
# dieses Skripts nichts anderes erlaubt als genau diese Aktionen):
#
#   status       Geraete-/IRQ-/Treiberzustand + LnkCtl/DevCtl2 kompakt
#   gpio-show    GPIO8/24-Pegel (GP_LVL an GPIOBASE) anzeigen
#   vendor-mode  Vendor-Zustand herstellen: GPIO8+24 LOW, LTR-Latenzen 3146us
#                in den Endpoint schreiben, LTR an (EP+RP)  -- REVERSIBEL
#   restore      GPIO8+24 HIGH (coreboot-Boot-Zustand), LTR aus
#   ltr-show     LTR-ECap-Werte + LTR-Enable-Bits beider Geraete
#   vendor-regs  Realtek-Vendor-Settings (PCI-Cfg 0x724/0x814/0x747) lesen
#                und dekodieren -- das BIOS muss diese Register fuellen!
#   vendor-cfg   Lenovo-Vendor-Settings live schreiben (0x724=0xAEFF9FEA,
#                0x814=0x00000060) wie DxeRealtekCrcInit -- normale Socket-Var.
#   vendor-cfg-rev  dito, aber reverse-socket-Variante (0x724=0xBEFF9FEA,
#                0x814=0x00004060) -- falls die normale nicht greift.
#   vendor-init  DER VOLLSTAENDIGE BEWEIS-TEST (firmware-getreu): Treiber raus,
#                komplette DxeRealtekCrcInit-Sequenz nachfahren -- PCI-Cfg-
#                Vendor-Settings (mit Unlock 0x817) + ALLE internen Register
#                inkl. der bisher fehlenden PHY[0x19]=0xfe6c und -- entscheidend --
#                PWR_GATE_CTRL(FE75)=0xf1 + PWD_SUSPEND_EN(FE76)=0xff (Karten-
#                Power-Gate!). Danach Treiber rein -> Karte sollte erscheinen.
#                Karte VORHER einstecken und stecken lassen.
#   vendor-init-rev  wie vendor-init, aber mit der ver>2-Tabelle DAT_3e0
#                (reverse-socket: 0x727=0xbe, 0x814=u16 0x4060) -- fuer Chips
#                mit IC-Version > 2 (FE90: dieses Geraet meldet Version 4!)
#   phy-test     (alt, UNVOLLSTAENDIG) schreibt ueber BAR0/HAIMR nur die
#                Vendor-PHY-/Force-Register (PHY[0x1e]=0x78eb, ASPM_FORCE_CTL,
#                PM_CLK_FORCE_CTL, L1SUB_CONFIG1, PETXCFG) -- ohne Power-Gate.
#                Durch vendor-init ersetzt; nur noch zum Vergleich.
#   phy-show     nur lesen: aktuelle PHY-/Force-Registerwerte
#   cd-diag      NUR LESEN: kompletter Card-Detect-Dump (BIPR/BIER, Karten-
#                Domaene FD50..FD73 inkl. CD_PAD_CTL, FPDCTL, FE5B/60/70/71,
#                FE75/76, IC-Version FE90, PETXCFG, PHY 0x00-0x1f)
#   cd-undo      Experiment: Boot-Init-Verdaechtige rueckbauen (FE75->0xf0,
#                FE76->0x00, CD_PAD_CTL->0x00, FPDCTL-Loeschung) -- nach jedem
#                Schritt BIPR/SD_EXIST pruefen; fluechtig, Reboot stellt alles
#                wieder her
#   reprobe      rtsx_pci-Treiber entladen + neu laden (volle Re-Init;
#                mit debug-on loggt der Probe die Cfg-Register)
#   debug-on     Kernel dynamic debug fuer rtsx/mmc AN (gespraechiges Log)
#   debug-off    ... wieder AUS
#
# Alles ist fluechtig; ein Reboot stellt den coreboot-Zustand wieder her.
set -euo pipefail
[[ $EUID -ne 0 ]] && { echo "root noetig (sudo $0 ...)" >&2; exit 1; }

EP=$(lspci -D -d 10ec:5227 | awk '{print $1}' | head -1)
[[ -z "$EP" ]] && { echo "RTS5227 nicht gefunden" >&2; exit 1; }
RP=$(basename "$(readlink -f "/sys/bus/pci/devices/$EP/..")")

# --- GPIO-Zugriff: GP_LVL (GPIO 0-31) liegt an GPIOBASE+0x0C (IO-Space).
# GPIO8 = Bit 8 (= Byte +0x0D Bit 0), GPIO24 = Bit 24 (= Byte +0x0F Bit 0).
# Wir machen Read-Modify-Write NUR auf dem jeweiligen einzelnen Byte.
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
# (Byte-Offset im GP_LVL, Bit im Byte, Name)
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

# --- LTR: Extended Capability 0x150 beim RTS5227 (lspci-verifiziert).
# +4 = Max Snoop Latency, +6 = Max No-Snoop Latency. 0x1003 = 3145728 ns,
# exakt der Wert der Lenovo-Firmware. DevCtl2 Bit 10 = LTR Enable.
LTRCAP=0x150
ltr_show() {
	local s n d2e d2r
	s=$(setpci -s "$EP" $LTRCAP+4.w); n=$(setpci -s "$EP" $LTRCAP+6.w)
	d2e=$(setpci -s "$EP" CAP_EXP+0x28.w); d2r=$(setpci -s "$RP" CAP_EXP+0x28.w)
	echo "  Endpoint LTR-Latenzen: snoop=0x$s nosnoop=0x$n (vendor: 0x1003)"
	echo "  LTR-Enable: Endpoint=$(( (0x$d2e>>10)&1 ))  RootPort=$(( (0x$d2r>>10)&1 ))  (vendor: 1/1)"
}

case "${1:-}" in
status)
	echo "== $EP (RTS5227) hinter $RP =="
	echo "-- IRQ-Zaehler --"; awk '/rtsx/' /proc/interrupts
	echo "-- LnkCtl (ASPM) --"
	printf "  RootPort: 0x%s   Endpoint: 0x%s\n" \
		"$(setpci -s "$RP" CAP_EXP+0x10.w)" "$(setpci -s "$EP" CAP_EXP+0x10.w)"
	ltr_show
	echo "-- GPIOs --"; gpio_py show
	echo "-- mmc-Host --"; ls /sys/class/mmc_host/mmc0/ | grep '^mmc0:' || echo "  keine Karte angemeldet"
	;;
gpio-show)   gpio_py show ;;
carddetect)
	# Liest bei ENTLADENEM Treiber den Card-Detect-Status direkt aus BAR0/BIPR.
	# SD_EXIST (Bit16) = der Reader sieht physisch eine SD-Karte im Slot.
	echo "== Treiber entladen, Card-Detect (BAR0+0x14 BIPR) lesen =="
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
    print(f"  BAR0-Zugriff fehlgeschlagen: {e}"); sys.exit(3)
def rd32(o): return struct.unpack_from("<I", mm, o)[0]
def wr32(o,v): struct.pack_into("<I", mm, o, v & 0xFFFFFFFF)
HAIMR=0x10
def reg_write(a,m,d):
    wr32(HAIMR, 0xC0000000|((a&0x3FFF)<<16)|(m<<8)|d)
    for _ in range(1024):
        if (rd32(HAIMR)&0x80000000)==0: return
# Card-Detect aktivieren, damit SD_EXIST den echten Pin zeigt:
#   SD_CD_EN_ONLY in CARD_DETECT-Steuerregister; sicherheitshalber mehrfach lesen
reg_write(0xFD30, 0xFF, 0x00)   # CARD_PWR_CTL: nichts schalten, nur sicher definiert
for _ in range(3):
    bipr = rd32(0x14); time.sleep(0.05)
print(f"  RTSX_BIPR (0x14) = 0x{bipr:08x}")
sd = bool(bipr & (1<<16)); ms = bool(bipr & (1<<17)); wp = bool(bipr & (1<<19))
print(f"    SD_EXIST  (Bit16): {'JA -- SD-Karte im Slot erkannt' if sd else 'NEIN -- kein SD-Medium erkannt'}")
print(f"    MS_EXIST  (Bit17): {ms}")
print(f"    SD_WRITE_PROTECT (Bit19): {wp}")
PYEOF
	modprobe rtsx_pci rtsx_pci_sdmmc 2>&1
	sleep 1
	;;
vendor-mode)
	echo "== Stelle Vendor-Zustand her =="
	echo "-- GPIO8+24 -> LOW --";  gpio_py low
	echo "-- LTR-Latenzen 0x1003 in Endpoint, LTR an (EP+RP) --"
	setpci -s "$EP" $LTRCAP+4.w=1003
	setpci -s "$EP" $LTRCAP+6.w=1003
	setpci -s "$RP" CAP_EXP+0x28.w=0400:0400
	setpci -s "$EP" CAP_EXP+0x28.w=0400:0400
	ltr_show
	echo "FERTIG. Jetzt SD-Karte (neu) einstecken."
	;;
restore)
	echo "-- GPIO8+24 -> HIGH (coreboot-Bootzustand) --"; gpio_py high
	setpci -s "$EP" CAP_EXP+0x28.w=0000:0400
	setpci -s "$RP" CAP_EXP+0x28.w=0000:0400
	echo "-- LTR aus --"; ltr_show
	;;
ltr-show)    ltr_show ;;
vendor-regs)
	r1=$(setpci -s "$EP" 724.l); r2=$(setpci -s "$EP" 814.l); r3=$(setpci -s "$EP" 747.b)
	python3 - "$r1" "$r2" "$r3" <<'PYEOF'
import sys
r1, r2, r3 = int(sys.argv[1], 16), int(sys.argv[2], 16), int(sys.argv[3], 16)
print(f"  PCR_SETTING_REG1 (0x724) = 0x{r1:08x}")
print(f"    vendor_setting_valid : {'JA' if not (r1 & 0x1000000) else 'NEIN (Bit24 gesetzt)'}")
print(f"    aspm_en              : {(r1 >> 28) & 3}")
print(f"    sd30_drive_sel_1v8   : {(r1 >> 26) & 3}")
print(f"    card_drive_sel|bit   : {((r1 >> 25) & 1) << 6}")
print(f"    mmc_support (Bit4)   : {bool(r1 & 0x10)}")
print(f"  PCR_SETTING_REG2 (0x814) = 0x{r2:08x}")
print(f"    sd30_drive_sel_3v3   : {(r2 >> 5) & 3}")
print(f"    reverse_socket(B14)  : {bool(r2 & 0x4000)}")
print(f"    cd_reverse (Bit23)   : {bool(r2 & 0x800000)}")
print(f"    wp_reverse (Bit22)   : {bool(r2 & 0x400000)}")
print(f"  PCR_SETTING_REG3 (0x747) = 0x{r3:02x}")
PYEOF
	;;
vendor-cfg|vendor-cfg-rev)
	if [[ "$1" == "vendor-cfg-rev" ]]; then R1=beff9fea; R2=00004060; V="reverse-socket"
	else R1=aeff9fea; R2=00000060; V="normal"; fi
	echo "== Schreibe Lenovo-Vendor-Settings ($V) in $EP =="
	echo "   vorher: 0x724=0x$(setpci -s "$EP" 724.l)  0x814=0x$(setpci -s "$EP" 814.l)"
	setpci -s "$EP" 817.b=80          # Vendor-Unlock (wie DxeRealtekCrcInit)
	setpci -s "$EP" 724.l=$R1
	setpci -s "$EP" 814.w=${R2:4:4}
	setpci -s "$EP" 817.b=00          # Lock
	echo "   nachher:0x724=0x$(setpci -s "$EP" 724.l)  0x814=0x$(setpci -s "$EP" 814.l)"
	r=$(setpci -s "$EP" 724.l)
	if [[ "${r,,}" == "$R1" ]]; then
		echo "   -> Schreibzugriff HAT GEHALTEN. Jetzt: sd-debug reprobe, dann Karte rein."
	else
		echo "   -> ACHTUNG: Wert hielt NICHT ($r). Register evtl. nur per Vendor-Unlock"
		echo "      beschreibbar -- dann brauchen wir die Init-Sequenz, nicht nur setpci."
	fi
	;;
phy-test|phy-show)
	# Runtime-PM festnageln, damit BAR0 waehrend des Tests erreichbar bleibt.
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
        mm = fn(); print(f"  [Zugriff] {desc}: OK")
    except OSError as e:
        print(f"  [Zugriff] {desc}: FEHLER {e.errno} ({e.strerror})")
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
try_open("/dev/mem @ BAR0-phys", via_devmem)
if mm is None:
    print("  Kein Zugriffsweg moeglich -- bitte Ausgabe an mich.")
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

# Sanity: HAIMR muss antworten
probe = reg_read(0xFE57)
if probe is None:
    print("  FEHLER: HAIMR antwortet nicht (Geraet evtl. suspendiert). Abbruch.")
    sys.exit(2)

def dump(tag):
    p = phy_read(0x1e)
    print(f"  [{tag}] PHY[0x1e]={'0x%04x'%p if p is not None else '??'}  "
          f"ASPM_FORCE_CTL(FE57)=0x{reg_read(0xFE57):02x}  "
          f"PM_CLK_FORCE(FE58)=0x{reg_read(0xFE58):02x}  "
          f"L1SUB_CFG1(FE8D)=0x{reg_read(0xFE8D):02x}  "
          f"PETXCFG(FF03)=0x{reg_read(0xFF03):02x}")

print("== Ist-Zustand (coreboot) ==")
dump("vorher")
if mode == "phy-show":
    sys.exit(0)

print("== Schreibe Vendor-Sequenz (DxeRealtekCrcInit) ==")
reg_write(0xFE57, 0x13, 0x10)   # ASPM_FORCE_CTL
reg_write(0xFF03, 0x80, 0x80)   # PETXCFG
reg_write(0xFE8D, 0xFF, 0x00)   # L1SUB_CONFIG1
reg_write(0xFE58, 0xFF, 0x11)   # PM_CLK_FORCE_CTL
phy_write(0x1e, 0x78eb)         # PCIe-PHY-Tuning
dump("nachher")
print("\n  Vendor-PHY-Tuning ist gesetzt und bleibt bestehen.")
print("  JETZT die SD-Karte (neu) einstecken.")
PYEOF
	;;
cd-diag|cd-undo)
	# cd-diag: rein lesender Dump aller Card-Detect-relevanten Register.
	# cd-undo: setzt die seit dem Voll-Fix-Flash neuen Boot-Werte schrittweise
	#          zurueck und prueft nach jedem Schritt SD_EXIST in BIPR.
	# Beides laeuft bei GEBUNDENEM Treiber (BAR0-mmap parallel, nur kurze
	# HAIMR-Transaktionen); Geraet vorher in D0 festnageln.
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
    print("  FEHLER: HAIMR antwortet nicht. Abbruch."); sys.exit(2)

def bipr():
    v = rd32(0x14)
    return v, bool(v & (1<<16))

REGS = [
    (0xFC00, "FPDCTL          (Function-Power-Down)"),
    (0xFD50, "CARD_PWR_CTL"),
    (0xFD52, "CARD_SHARE_MODE"),
    (0xFD55, "CARD_OE"),
    (0xFD57, "CARD_GPIO_DIR"),
    (0xFD58, "CARD_GPIO"),
    (0xFD5C, "CARD_SELECT"),
    (0xFD69, "CARD_CLK_EN"),
    (0xFD73, "CD_PAD_CTL      (Bit1=SD_CD_DISABLE Bit4=FORCE_CD_SD_LOW Bit6=CD_AUTO_DISABLE)"),
    (0xFE5B, "CHANGE_LINK_STATE"),
    (0xFE60, "HOST_SLEEP_STATE"),
    (0xFE70, "SDIO_CFG"),
    (0xFE71, "PM_EVENT_DEBUG"),
    (0xFE75, "PWR_GATE_CTRL   (Bit0=PWR_GATE_EN Bits2:1=LDO3318 00=ON)"),
    (0xFE76, "PWD_SUSPEND_EN"),
    (0xFE90, "DUMMY_REG_RESET_0 (Bits3:0=IC-Version)"),
    (0xFF00, "AUTOLOAD_CFG0"),
    (0xFF03, "PETXCFG"),
]
def dump():
    v, sd = bipr()
    print(f"  BIPR (0x14) = 0x{v:08x}   SD_EXIST(Bit16): {'JA' if sd else 'NEIN'}")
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

print("== cd-diag: Ist-Zustand ==")
dump()
if mode == "cd-diag":
    sys.exit(0)

print("\n== cd-undo: schrittweiser Rueckbau der neuen Boot-Writes ==")
def step(desc, fn):
    fn(); time.sleep(0.3)
    v, sd = bipr()
    print(f"  {desc:<42s} -> BIPR=0x{v:08x} SD_EXIST={'JA' if sd else 'NEIN'}")
    return sd
if step("FE75 -> 0xf0 (PWR_GATE_EN aus, alter Boot)", lambda: reg_write(0xFE75,0xFF,0xF0)): sys.exit(0)
if step("FE76 -> 0x00 (PWD_SUSPEND_EN aus)",          lambda: reg_write(0xFE76,0xFF,0x00)): sys.exit(0)
if step("CD_PAD_CTL -> 0x00 (CD_ENABLE, kein Force)", lambda: reg_write(0xFD73,0xFF,0x00)): sys.exit(0)
if step("FPDCTL -> 0x00 (alle Power-Down-Bits weg)",  lambda: reg_write(0xFC00,0xFF,0x00)): sys.exit(0)
if step("CARD_CLK_EN -> 0x04 (SD-Takt an)",           lambda: reg_write(0xFD69,0xFF,0x04)): sys.exit(0)
print("  SD_EXIST weiterhin NEIN -- Dump nach Rueckbau:")
dump()
PYEOF
	;;
vendor-init|vendor-init-rev)
	# Firmware-getreue Komplett-Init (DxeRealtekCrcInit; vendor-init = ver<=2
	# Tabelle DAT_240, vendor-init-rev = ver>2 Tabelle DAT_3e0/reverse-socket):
	#   1) Treiber raus  -> wie vor dem OS, Geraet in D0 festnageln
	#   2) PCI-Cfg-Vendor-Settings (Unlock 0x817, 0x724..0x727, 0x80, 0x814)
	#      + RootPort 0x50 &= 0xbf  ueber den /sys-config-Knoten
	#   3) interne Register ueber BAR0/HAIMR: ASPM_FORCE_CTL, PETXCFG,
	#      L1SUB_CONFIG1, PM_CLK_FORCE_CTL, PHY[0x1e]=0x78eb, PHY[0x19]=0xfe6c,
	#      PWD_SUSPEND_EN=0xff, PWR_GATE_CTRL=0xf1   (genau die Tabellen
	#      DAT_240 + DAT_580 + DAT_5e0 aus dem Vendor-DXE-Modul)
	#   4) Treiber rein -> Karten-Detect laeuft mit gesetztem Power-Gate
	VARIANT=normal; [[ "$1" == *-rev ]] && VARIANT=rev
	echo "== Treiber entladen (firmware-aehnlicher Zustand, Variante: $VARIANT) =="
	modprobe -r rtsx_pci_sdmmc rtsx_pci 2>&1 || true
	sleep 1
	echo on > "/sys/bus/pci/devices/$EP/power/control" 2>/dev/null || true
	EP="$EP" RP="$RP" VARIANT="$VARIANT" python3 - <<'PYEOF'
import mmap, os, struct, sys, time
ep = os.environ["EP"]; rp = os.environ["RP"]
rev = os.environ.get("VARIANT") == "rev"
PROT = mmap.PROT_READ | mmap.PROT_WRITE

# ---- PCI-Config-Zugriff (erweiterter Bereich bis 0xfff per sysfs) ----
def cfg_open(bdf): return os.open(f"/sys/bus/pci/devices/{bdf}/config", os.O_RDWR)
epc = cfg_open(ep); rpc = cfg_open(rp)
def c_r8(fd,o): os.lseek(fd,o,0); return os.read(fd,1)[0]
def c_w8(fd,o,v): os.lseek(fd,o,0); os.write(fd,bytes([v & 0xff]))

# ---- BAR0/HAIMR-Zugriff (interne Register) ----
mm = None
def try_open(desc, fn):
    global mm
    if mm is not None: return
    try: mm = fn(); print(f"  [BAR0] {desc}: OK")
    except OSError as e: print(f"  [BAR0] {desc}: FEHLER {e.errno} ({e.strerror})"); mm=None
res0 = f"/sys/bus/pci/devices/{ep}/resource0"
try_open("sysfs resource0", lambda: mmap.mmap(os.open(res0, os.O_RDWR), 4096, mmap.MAP_SHARED, PROT))
def via_devmem():
    with open(f"/sys/bus/pci/devices/{ep}/resource") as f:
        start = int(f.readline().split()[0], 16)
    return mmap.mmap(os.open("/dev/mem", os.O_RDWR | os.O_SYNC), 4096, mmap.MAP_SHARED, PROT, offset=start)
try_open("/dev/mem @ BAR0-phys", via_devmem)
if mm is None:
    print("  Kein BAR0-Zugriff -- Abbruch."); sys.exit(3)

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
    print("  FEHLER: HAIMR antwortet nicht (Geraet suspendiert?). Abbruch."); sys.exit(2)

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

print("== Ist-Zustand (coreboot, Treiber entladen) ==")
dump("vorher")

print(f"== (A) PCI-Cfg-Vendor-Settings schreiben ({'DAT_3e0/reverse' if rev else 'DAT_240/normal'}) ==")
c_w8(epc, 0x817, 0x80)              # Unlock Vendor-Cfg-Write
for off,val in ((0x724,0xea),(0x725,0x9f),(0x726,0xff),(0x727,0xbe if rev else 0xae)):
    c_w8(epc, off, val)
c_w8(rpc, 0x50, c_r8(rpc,0x50) & 0xbf)   # RootPort: Common-Clock-Cfg-Bit loeschen
c_w8(epc, 0x80, c_r8(epc,0x80) & 0xbf)   # Endpoint: dito
c_w8(epc, 0x814, 0x60)
c_w8(epc, 0x815, 0x40 if rev else 0x00)  # 0x814 ist in DAT_3e0 ein u16 (0x4060)
c_w8(epc, 0x817, 0x00)              # Lock

print("== (B) interne Register (HAIMR) -- inkl. Power-Gate ==")
reg_write(0xFE57, 0x13, 0x10)      # ASPM_FORCE_CTL
reg_write(0xFF03, 0x80, 0x80)      # PETXCFG
reg_write(0xFE8D, 0xFF, 0x00)      # L1SUB_CONFIG1
reg_write(0xFE58, 0xFF, 0x11)      # PM_CLK_FORCE_CTL
phy_write(0x1e, 0x78eb)            # PCIe-PHY (DAT_240)
phy_write(0x19, 0xfe6c)            # PCIe-PHY (DAT_580)
reg_write(0xFE76, 0xFF, 0xFF)      # PWD_SUSPEND_EN (DAT_5e0)
reg_write(0xFE75, 0xFF, 0xF1)      # PWR_GATE_CTRL  (DAT_5e0) <- Karten-Power!

dump("nachher")
print("  Vollstaendige Vendor-Init gesetzt.")
PYEOF
	echo "== Treiber wieder laden -> Karten-Detect =="
	modprobe rtsx_pci && modprobe rtsx_pci_sdmmc
	sleep 3
	echo "-- mmc-Host --"; ls /sys/class/mmc_host/mmc0/ 2>/dev/null | grep '^mmc0:' \
		&& echo "  ===> KARTE ANGEMELDET <===" || echo "  (noch keine Karte)"
	ls -l /dev/mmcblk* 2>/dev/null || true
	;;
reprobe)
	echo "== rtsx_pci komplett neu laden =="
	modprobe -r rtsx_pci_sdmmc rtsx_pci 2>&1 || true
	sleep 1
	modprobe rtsx_pci && modprobe rtsx_pci_sdmmc
	sleep 2
	echo "neu geladen; Probe-Log siehe journalctl -k"
	;;
debug-on)
	mount | grep -q debugfs || mount -t debugfs none /sys/kernel/debug
	for m in rtsx_pci rtsx_pci_sdmmc mmc_core mmc_block; do
		echo "module $m +p" > /sys/kernel/debug/dynamic_debug/control 2>/dev/null || true
	done
	echo "dynamic debug AN (rtsx_pci, rtsx_pci_sdmmc, mmc_core, mmc_block)"
	;;
debug-off)
	for m in rtsx_pci rtsx_pci_sdmmc mmc_core mmc_block; do
		echo "module $m -p" > /sys/kernel/debug/dynamic_debug/control 2>/dev/null || true
	done
	echo "dynamic debug AUS"
	;;
*)
	grep '^#   ' "$0" | sed 's/^#   //'
	exit 1
	;;
esac
