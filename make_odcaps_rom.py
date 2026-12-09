#!/usr/bin/env python3
"""Rebuild v620-odcaps.rom from a clean V620 VBIOS dump.

The VBIOS image is dumped in the guest from debugfs:
    cat /sys/kernel/debug/dri/0/amdgpu_vbios > v620_vbios.rom  (26624 bytes)

The 2470-byte smu11 PowerPlay table lives verbatim inside it. This script
enables the first four OverDrive capability flags in that table:
    cap 0 GFXCLK_LIMITS, cap 1 GFXCLK_CURVE, cap 2 UCLK_LIMITS, cap 3 POWER_LIMIT
then fixes the ATOM ROM 8-bit checksum (byte 0x21, whole image sums to 0 mod 256).

Usage:
    python3 make_odcaps_rom.py [--power-floor W] [input.rom] [output.rom]
    (defaults: v620_vbios.rom -> v620-odcaps.rom; with two cards, give each
    its own output name, e.g. v620-2-odcaps.rom, or the second run overwrites
    the first card's image)

Optional --power-floor W lowers the minimum power cap the driver allows
(normally 232 W = 250 W default x (100 - 7) %). It rewrites the OverDrive
POWERPERCENTAGE minimum, the same table field amdgpu reads to compute
power1_cap_min. Verified at 170 W: the SMU holds the card to the cap.

Deploy on the Proxmox host:
    cp v620-odcaps.rom /usr/share/kvm/
    qm set <VMID> -hostpci0 0000:XX:00,pcie=1,romfile=v620-odcaps.rom
    qm shutdown <VMID> && qm start <VMID>
"""
import argparse
import math
import struct
import sys

PPTABLE_HEADER = bytes.fromhex("a6090f00")  # structuresize=2470, fmt rev 15, content rev 0
OD_CAPS_OFFSET = 194                        # overdrive_table.cap[0..3] within the pptable
CHECKSUM_OFFSET = 0x21
OD_MIN_POWERPCT_OFFSET = 514                # overdrive_table.min[POWERPERCENTAGE] (uint32)
PPT0_AC_OFFSET = 814                        # smc_pptable SocketPowerLimitAc[PPT0] (uint16, W)


def fail(msg):
    sys.exit(f"error: {msg}")


ap = argparse.ArgumentParser(description="Enable OverDrive caps in a V620 VBIOS dump.")
ap.add_argument("src", nargs="?", default="v620_vbios.rom")
ap.add_argument("dst", nargs="?", default="v620-odcaps.rom")
ap.add_argument("--power-floor", type=int, metavar="W",
                help="also lower the minimum power cap to about W watts (125-232)")
args = ap.parse_args()
src, dst = args.src, args.dst
if dst == src:
    fail("output would overwrite the input dump")

rom = bytearray(open(src, "rb").read())
if rom[:2] != b"\x55\xaa":
    fail("not a PCI option ROM (no 55 AA signature) — bad dump?")
if sum(rom) % 256 != 0:
    fail("input ROM checksum invalid — bad dump?")

base = rom.find(PPTABLE_HEADER)
if base == -1:
    fail("smu11 PowerPlay table not found — not a V620/Navi 21 VBIOS?")
if rom.find(PPTABLE_HEADER, base + 1) != -1:
    fail("PowerPlay table signature found more than once — refusing to guess")
print(f"pptable at {base:#x}")

caps = rom[base + OD_CAPS_OFFSET:base + OD_CAPS_OFFSET + 4]
if any(c not in (0, 1) for c in caps):
    fail(f"unexpected OD cap bytes {list(caps)} — unknown table layout")
rom[base + OD_CAPS_OFFSET:base + OD_CAPS_OFFSET + 4] = b"\x01" * 4

if args.power_floor is not None:
    default_w = struct.unpack_from("<H", rom, base + PPT0_AC_OFFSET)[0]
    old_pct = struct.unpack_from("<I", rom, base + OD_MIN_POWERPCT_OFFSET)[0]
    if default_w != 250 or old_pct != 7:
        fail(f"unexpected power fields (default {default_w} W, floor {old_pct} %) — "
             "already patched, or an unknown VBIOS revision; not patching the power floor")
    if not 125 <= args.power_floor <= 232:
        fail("--power-floor must be 125-232 W (tested: a 170 W floor)")
    pct = math.ceil(100 - args.power_floor * 100 / default_w)
    struct.pack_into("<I", rom, base + OD_MIN_POWERPCT_OFFSET, pct)
    print(f"power floor: {default_w * (100 - pct) // 100} W (min power percentage {old_pct} -> {pct})")

rom[CHECKSUM_OFFSET] = (rom[CHECKSUM_OFFSET] - (sum(rom) % 256)) % 256
if sum(rom) % 256 != 0:
    fail("checksum fix failed")

open(dst, "wb").write(bytes(rom))
print(f"wrote {dst}")
