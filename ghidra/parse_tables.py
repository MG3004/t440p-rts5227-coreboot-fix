#!/usr/bin/env python3
import struct, os
p = os.path.expanduser("~/t440p-sd-projekt/ghidra/DxeRealtekCrcInit.efi")
b = open(p,"rb").read()
# VMA == file offset here (image base 0x10000 -> VMA 0x10240 = file 0x240)
def u8(o):  return b[o]
def u16(o): return struct.unpack_from("<H",b,o)[0]
def u32(o): return struct.unpack_from("<I",b,o)[0]
def u64(o): return struct.unpack_from("<Q",b,o)[0]

ECAM = 0xf8000000
def decode_addr(a):
    # ECAM: base + (bus<<20)+(dev<<15)+(fun<<12)+reg
    if a < ECAM or a > ECAM+0x10000000:
        return "(non-ECAM 0x%x)"%a
    off = a-ECAM
    bus=(off>>20)&0xff; dev=(off>>15)&0x1f; fun=(off>>12)&0x7; reg=off&0xfff
    return "%02x:%02x.%x reg 0x%x"%(bus,dev,fun,reg)

WIDTH={0:"u8 ",1:"u16",2:"u32"}

def table24(off,n,name):
    print("\n=== %s @0x%x  (%d entries, 24-byte/MMIO format)"%(name,off,n))
    for i in range(n):
        e=off+i*0x18
        addr=u64(e); w=u8(e+8); andm=u32(e+12); orv=u32(e+16); wait=u8(e+20)
        print("  [%2d] addr=0x%08x %-22s %s  AND=0x%08x OR=0x%08x  wait=%d"%(
            i, addr, decode_addr(addr), WIDTH.get(w,"?%d"%w), andm, orv, wait))

def table16(off,n,name,base=None):
    print("\n=== %s @0x%x  (%d entries, 16-byte/SMM-RMW format)%s"%(
        name,off,n,("  base=ECAM+endpoint" if base else "")))
    for i in range(n):
        e=off+i*0x10
        offr=u16(e); w=u8(e+2); v4=u32(e+4); v8=u32(e+8); wait=u8(e+0xc)
        print("  [%2d] cfgreg=0x%04x %s  AND=0x%08x OR=0x%08x  wait=%d"%(
            i, offr, WIDTH.get(w,"?%d"%w), v4, v8, wait))

# 24-byte tables (used via FUN_00010bd4 with full MMIO addresses)
table24(0x240, 0x11, "DAT_240  bootpath ver<=2")
table24(0x3e0, 0x11, "DAT_3e0  bootpath ver>2")
table24(0x580, 4,    "DAT_580  bootpath block2")
table24(0x5e0, 2,    "DAT_5e0  bootpath block3")
table24(0x610, 4,    "DAT_610  FUN_de4 securityconfig-gated")
# 16-byte tables (used via FUN_00011058 with cfg-space offsets)
table16(0x670, 0x10, "DAT_670  SMM ver<=2", base=True)
table16(0x770, 0x10, "DAT_770  SMM ver>2",  base=True)
table16(0x870, 4,    "DAT_870  SMM block2", base=True)
table16(0x8b0, 2,    "DAT_8b0  SMM block3", base=True)
table16(0x8d0, 4,    "DAT_8d0  SMM securityconfig-gated", base=True)
