# AMD Radeon Pro V620 soft unlock — clock & power control on Linux

Working core-clock, VRAM-clock and power-limit control on the Radeon Pro V620
under Linux — **no VBIOS flash, no compute units lost, fully reversible**.

The V620 is a 32 GB Navi 21 cloud-gaming card that turns up cheap on the used
market, but its firmware locks all clock and power controls when the card is
passed through to a VM: no OverDrive, a fixed ~1825 MHz core pstate, and a
hard-locked 250 W power cap. LACT, CoreCtrl and raw sysfs all come up empty.

This repo unlocks it by patching **4 bytes** in a dump of the card's own VBIOS
and handing the patched image to QEMU as a virtual ROM (`romfile=`) — or, on
bare metal, through an ACPI table at boot (verified by users). Nothing is
written to the physical card.

**Measured result** (PyTorch fp16 4096³ matmul, ROCm):

| OD core clock cap | Throughput |
|-------------------|------------|
| 900 MHz           | 13.8 TFLOPS |
| 1500 MHz          | 22.6 TFLOPS |
| 2650 MHz          | 32.1 TFLOPS |

These are short (seconds-long) runs that prove the cap is applied. They do
**not** prove 2650 MHz is a safe sustained setting: see [Warnings](#-warnings).

Plus: power limit adjustable 232–275 W (previously locked at 250) — or down to
**170 W** with an optional floor patch (`--power-floor`) — VRAM overclockable to
1075 MHz, multi-card helper tools, and LACT works normally.

## Why not the W6800 cross-flash?

The known community route is flashing the (signed, flashable) W6800 VBIOS onto
the V620. That works, but the W6800 image is configured for **60 compute
units — you lose 12 of the V620's 72 CUs**, and a flash is never zero-risk.

It also turns out to be unnecessary: the V620's own PowerPlay table already
contains a complete, sane OverDrive section (500–2650 MHz core, 674–1075 MHz
VRAM, ±10 % power) — AMD just shipped it with all 32 OverDrive **capability
flags zeroed**. Flip four of them and the driver exposes everything.

## Why the weird delivery mechanism?

You can't just fix those bytes in place:

- **Flashing a modified image is impossible** — RDNA2 VBIOSes are signed and
  verified by the card's PSP.
- **Runtime writes hard-wedge the SMU.** Both `pp_features` (force-enabling the
  DPM feature) and the sysfs `pp_table` override (which triggers an SMU reset)
  lock the firmware up ("`SMU: I'm not done with your previous command`"). The
  V620 has **no FLR reset**, so in a passthrough VM a wedged SMU survives VM
  restarts (QEMU dies with a `pci_irq_handler` assertion) and bus resets —
  only a full **host** reboot recovers the card. Ask us how we know.

But in a passthrough VM there's a clean third path: QEMU's `romfile=` option
replaces the ROM BAR content the guest sees. The guest driver reads the VBIOS —
patched PowerPlay table included — during its normal boot init and hands it to
the SMU at the one moment the firmware accepts it. No flash, no runtime reset.
Delete `romfile=` and everything reverts.

Not using a VM? The same delivery idea has a baremetal equivalent, verified by
users, that feeds the driver a patched image at boot through ACPI without
`romfile=` and without flashing — see
[Baremetal (no VM) variant](#baremetal-no-vm-variant--acpi-atrm-override) below.

## Requirements

- V620 passed through to a Linux VM; plain QEMU/libvirt works the same way as
  Proxmox. Tested:
  - **2026-07:** Proxmox 9.1, one V620, Ubuntu 24.04 guest (kernel 6.8, amdgpu
    DKMS 6.10.5, ROCm 6.3, SMU firmware 58.90).
  - **2026-12:** Proxmox 9.2 (host kernel 6.17), **two V620s in one** Ubuntu
    24.04 guest on kernel 7.0 (HWE) with the **in-kernel amdgpu driver** — no
    DKMS needed — and ROCm 6.3. Same patched ROM, unchanged.
  - Users report it also works with AMD's DKMS 6.19 driver and on bare metal
    (see [issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2) and [issue #3](https://github.com/Tamalero/amd-v620-soft-unlock/issues/3)).
- Root on host and guest.
- The GPU already working in the guest (amdgpu bound, ROCm/Vulkan functional).

# Passthrough VM — step by step

This is the tested path (Proxmox + Ubuntu guest). For a machine running amdgpu
directly on the metal, skip to [Baremetal (no VM)
variant](#baremetal-no-vm-variant--acpi-atrm-override).

## Step 1 — enable OverDrive in the guest kernel

The romfile patch makes the firmware *accept* OverDrive; this flag makes the
driver *expose* it. You need both. In the **guest**:

```bash
# /etc/default/grub
GRUB_CMDLINE_LINUX_DEFAULT="... amdgpu.ppfeaturemask=0xffffffff"
sudo update-grub
```

Don't reboot yet.

## Step 2 — dump the VBIOS from the guest

```bash
sudo cat /sys/kernel/debug/dri/0/amdgpu_vbios > v620_vbios.rom
```

`dri/0` is only right if the V620 is `card0`. With another GPU, an iGPU or a
second V620, find the card by its PCI device id instead. Newer kernels also name
the debugfs directory by PCI address, which is unambiguous:

```bash
# list V620s (device id 0x73a1) with their PCI address
for c in /sys/class/drm/card[0-9]*; do
  [ "$(cat $c/device/device 2>/dev/null)" = "0x73a1" ] && echo "${c##*/} $(basename $(readlink $c/device))"
done
sudo cat /sys/kernel/debug/dri/0000:01:00.0/amdgpu_vbios > v620_vbios.rom   # use your address
```

With two cards, dump each one separately. The dump is ~26 KB — that's normal; it's the ATOM image the driver uses, not a
full flash dump.

> VBIOS images are AMD's copyrighted firmware, so this repo ships **no ROMs** —
> you patch your own card's dump, which also guarantees a match with your exact
> VBIOS revision.

## Step 3 — patch it

```bash
python3 make_odcaps_rom.py v620_vbios.rom
# -> writes v620-odcaps.rom

# second card: name the output, or it overwrites the first card's image
python3 make_odcaps_rom.py v620_vbios-2.rom v620-2-odcaps.rom
```

[`make_odcaps_rom.py`](make_odcaps_rom.py) locates the smu11 PowerPlay table by
signature, sets `overdrive_table.cap[0..3]` (GFXCLK_LIMITS, GFXCLK_CURVE,
UCLK_LIMITS, POWER_LIMIT) to 1, and fixes the ATOM 8-bit checksum. It checks
every step and refuses inputs it doesn't recognize (no option-ROM signature,
bad checksum, no table or more than one, unexpected cap bytes).

Optional sanity check with [upp](https://github.com/sibradzic/upp):
`pip install upp && upp -p v620-odcaps.rom dump | grep -A8 "cap:"` — caps 0–3
should read `1`.

## Step 4 — attach the ROM to the VM

Proxmox:

```bash
cp v620-odcaps.rom /usr/share/kvm/
qm set <VMID> -hostpci0 0000:XX:00,pcie=1,romfile=v620-odcaps.rom
qm shutdown <VMID> && qm start <VMID>
```

Keep your existing hostpci options; only `romfile=` is new.

**Two or more cards:** give each card its own patched dump and its own
`romfile=`, e.g.

```bash
qm set <VMID> -hostpci0 0000:XX:00,pcie=1,romfile=v620-odcaps.rom
qm set <VMID> -hostpci1 0000:YY:00,pcie=1,romfile=v620-2-odcaps.rom
```

Two cards with the same VBIOS revision may produce byte-identical files; keep
one file per card anyway, so a firmware update on one card can't leave it
booting the other card's image. On libvirt use
`<rom file="/path/v620-odcaps.rom"/>` inside the `<hostdev>`; on raw QEMU append
`romfile=` to the `-device vfio-pci` arguments.

## Step 5 — verify

```bash
cat /sys/class/drm/card0/device/pp_od_clk_voltage
```

(`card0` here and below stands for whichever `cardN` is your V620 — see Step 2.)
Expected:

```
OD_SCLK:  0: 500Mhz   1: 2364Mhz
OD_MCLK:  0: 97Mhz    1: 1000MHz
OD_RANGE: SCLK: 500Mhz 2650Mhz
          MCLK: 674Mhz 1075Mhz
```

Newer kernels also print an `OD_VDDGFX_OFFSET: 0mV` line; that's normal.

Power cap range should now read 232–275 W:

```bash
cat /sys/class/drm/card0/device/hwmon/hwmon*/power1_cap_{min,max}
```

Set clocks the standard AMD way:

```bash
d=/sys/class/drm/card0/device
echo "s 1 2650" > $d/pp_od_clk_voltage   # core soft max (MHz)
echo "m 1 1075" > $d/pp_od_clk_voltage   # VRAM max (MHz)
echo "c"        > $d/pp_od_clk_voltage   # commit
```

`echo r > pp_od_clk_voltage && echo c > pp_od_clk_voltage` restores stock.

**An idle card reports 0 MHz.** At idle `pp_dpm_sclk` shows the sleep level
(`S: 0Mhz *`) and `freq1_input` reads 0. Under load, `pp_dpm_sclk`,
`freq1_input` and `gpu_metrics` all report live clocks. (An earlier version of
this README said the sensor *always* reads 0; that was measured on an idle
card.) To prove the cap actually changes performance, run
[`tools/odbench.sh`](tools/odbench.sh): it runs the matmul test from the table
above, natively or in a ROCm PyTorch container.

[`tools/v620`](tools/v620) is a small helper wrapping all of this. It finds
every V620 by PCI device id and applies to all of them unless `-g <n>` picks
one: `v620 core 2000`, `v620 vram 1075`, `v620 power 232`, `v620 status`,
`v620 watch`, `v620 levels`, `v620 mem 96` (DPM-level VRAM forcing),
`v620 profile compute`, `v620 low|auto`.

## LACT

Once the OD table exists, [LACT](https://github.com/ilya-zlobintsev/LACT) works
normally. For a headless VM install the `lact-headless` package from its
releases page, then:

```bash
systemctl enable --now lactd
```

To control it from a desktop GUI on your LAN, add to the `daemon:` section of
`/etc/lact/config.yaml` in the VM:

```yaml
  tcp_listen_address: 0.0.0.0:12853
```

restart `lactd`, and use *Connect to remote daemon* in the GUI. Only expose the
port on a trusted LAN — the daemon has no authentication.

## Making settings persistent

Every sysfs write above (and every `tools/v620` command) is **live only** and is
lost when the VM reboots.

- **Power cap and profile → LACT.** `lact cli -g <id> power-limit set 232`
  saves the cap to `/etc/lact/config.yaml`, and `lactd` re-applies it at boot.
  An unconfigured `lactd` persists nothing.
- **Core-clock soft max → [`tools/v620-coreclk.service`](tools/v620-coreclk.service).**
  LACT's CLI (tested with `lact-headless` 0.9.1) has no clock command, so this
  oneshot unit re-applies the soft max after `lactd` has finished starting.
- ⚠️ **A live LACT power-limit change wipes the core soft max.** The card jumps
  back to its default clocks the moment the new cap applies. In the case that
  found it, it then ran hotter and slower than before the change. After changing
  the cap at runtime, `systemctl restart v620-coreclk.service` and check that
  `OD_SCLK 1:` shows your value again.

## Optional: lower the power floor below 232 W

The 232 W minimum is not a hardware limit. amdgpu computes it from the same
VBIOS table: `250 W default × (100 − 7) %`, where 7 is the OverDrive
power-percentage minimum (`sienna_cichlid_init_ppt_limits()`), and it rejects
any cap below that. The patcher can lower that minimum while it sets the caps:

```bash
python3 make_odcaps_rom.py --power-floor 170 v620_vbios.rom v620-odcaps.rom
```

After booting with that ROM, `power1_cap_min` reads 170 and any cap from 170 to
275 W can be set (`v620 power 170` or LACT). Tested 2026-12 in a passthrough VM,
under a mixed matmul + VRAM-copy load, against a second card on the normal ROM:

| Cap | Measured draw | Core clock | Junction |
|-----|---------------|------------|----------|
| 232 W (normal floor) | 215–231 W | 1850–1970 MHz | up to 79 °C |
| 200 W | 187–200 W | 1670–1940 MHz | up to 78 °C |
| 170 W | 159–173 W | 1340–1830 MHz | ~71 °C |

The SMU holds the card to the cap; the memory clock stayed at 1000 MHz, and
there were no SMU errors. Only a 170 W floor has been tested; the patcher refuses
values below 125 W. The ROM's default cap is still 250 W, so set your cap
explicitly (and persist it with LACT).

# Baremetal (no VM) variant — ACPI ATRM override

> **Status: verified by users, not tested by the author.** The steps below
> summarise two independent reports, [issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2) and [issue #3](https://github.com/Tamalero/amd-v620-soft-unlock/issues/3), where
> the unlock was confirmed on bare metal (`OD_RANGE` 500–2650 / 674–1075 MHz,
> power cap 232–275 W). Their full tooling is in
> [Josephur/AMD-V620](https://github.com/Josephur/AMD-V620). Read the
> [Warnings](#-warnings) first, and keep a recovery boot entry ready.

> **Correction (2026-12):** an earlier version of this section said to inject a
> patched **VFCT** table through the initramfs. **That cannot work on a stock
> kernel.** The initrd ACPI override only accepts table signatures on a fixed
> whitelist (`table_sigs[]` in
> [`drivers/acpi/tables.c`](https://github.com/torvalds/linux/blob/master/drivers/acpi/tables.c)).
> VFCT isn't on it, so the table is dropped with
> `ACPI OVERRIDE: Unknown signature`. Thanks to the reporter of
> [issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2) for finding this.

## How it works

Without a hypervisor there's no `romfile=`, but the driver can still be handed
the patched image at boot. For a discrete GPU, amdgpu looks for its VBIOS in
this order:

```
ATRM (ACPI method)  →  VFCT (ACPI table)  →  VRAM BAR  →  platform  →  ROM BAR
```

`ATRM` is an ACPI *method*, not a table. amdgpu calls the first `ATRM` it
finds on any PCI display device, whichever card owns it. A headless V620
behind a PCIe switch usually has no ACPI node of its own, but an iGPU normally
does. **SSDT** tables *are* on the override whitelist, so an injected SSDT can
add an `ATRM` method under the iGPU's ACPI node that returns your patched
image. The driver then reads the patched PowerPlay table at init and hands it to
the SMU, exactly as `romfile=` does in a VM. Nothing is flashed, and there are
no runtime `pp_table` writes.

You can't flash the patched image instead: RDNA2 VBIOSes are PSP-signed, so an
unsigned modified image is rejected at flash time.

## Steps (outline)

1. **Kernel flag.** Add `amdgpu.ppfeaturemask=0xffffffff` to the host's kernel
   command line, as in the VM's Step 1.
2. **Dump and patch.** Same as the VM's Steps 2–3, on the metal. Pick the card
   by PCI address, not `dri/0`.
3. **Find the ACPI scope, don't assume it.** The iGPU's path differs per board
   (`\_SB.PCI0.GFX0` on one report, `\_SB.PC00.GFX0` on others). A wrong
   scope still loads the table and the boot looks fine, but the unlock silently
   isn't there (`Could not resolve symbol … AE_NOT_FOUND`). Derive it from the
   DSDT (`iasl -d`), e.g. the device with `_ADR 0x00020000`.
4. **Check whether firmware already defines `ATRM`:**
   ```bash
   for f in /sys/firmware/acpi/tables/DSDT /sys/firmware/acpi/tables/SSDT*; do
     sudo grep -aq ATRM "$f" && echo "ATRM in: $f"
   done
   ```
   - **No hit:** add a new SSDT with the `ATRM` method ([issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2)).
   - **Hit:** adding a second `ATRM` fails with `AE_ALREADY_EXISTS`, and amdgpu
     falls back to the ROM BAR. Instead, **override that firmware SSDT**: same
     signature, OEM ID and OEM Table ID, a higher OEM revision, the original
     content minus its `ATRM`, plus yours ([issue #3](https://github.com/Tamalero/amd-v620-soft-unlock/issues/3)).
5. **Build the SSDT.** The shape is:
   ```asl
   DefinitionBlock ("", "SSDT", 2, "V620", "ATRMOVR", 0x00000001)
   {
       External (\_SB.PCI0.GFX0, DeviceObj)          // your scope from step 3
       Scope (\_SB.PCI0.GFX0)
       {
           Name (VBIO, Buffer (0x00040000) { /* patched ROM, 0xFF-padded to 256 KiB */ })
           Method (ATRM, 2, Serialized) { Return (Mid (VBIO, Arg0, Arg1)) }
       }
   }
   ```
   Pad to the full 256 KiB, because amdgpu reads exactly 64 × 4 KiB. `iasl` is
   very slow on a buffer this size (minutes); the reporters either waited or
   emitted the AML directly. **Validate the AML before booting it:**
   malformed AML can freeze the boot at *Loading initial ramdisk* with no error
   shown.
6. **Inject it through the initramfs.** Put it in an **uncompressed** cpio at
   `kernel/firmware/acpi/` and load that cpio *before* the real initramfs
   ([kernel doc](https://docs.kernel.org/admin-guide/acpi/initrd_table_override.html);
   needs `CONFIG_ACPI_TABLE_UPGRADE`). Reported bootloader specifics:
   - **Ubuntu 24.04 GRUB:** use `GRUB_EARLY_INITRD_LINUX_CUSTOM`.
     `GRUB_EARLY_INITRD_LINUX_ALL` silently does nothing there.
   - **Limine:** add a `module_path:` line for the cpio before the initramfs,
     and a post-hook so regenerated entries keep it ([issue #3](https://github.com/Tamalero/amd-v620-soft-unlock/issues/3)).
7. **Verify with dmesg.** Each line can appear while the chain still fails; only
   the second one proves the unlock:
   ```
   ACPI: Table Upgrade: install [SSDT-…]          (or "override" in the step-4 hit case)
   amdgpu 0000:XX:00.0: Fetched VBIOS from ATRM    <- the proof line
   amdgpu 0000:XX:00.0: use vbios provided pptable
   ```
   Then `pp_od_clk_voltage` shows the same `OD_RANGE` as the VM route, and
   `tools/v620`, LACT and the persistence unit work the same way.

## Baremetal caveats

- **Recovery is a reboot, not a config edit.** If the table hangs the boot,
  edit the entry in the bootloader (GRUB: `e`, remove the cpio from the
  `initrd` line) or boot a spare entry without it.
- **Card numbering can change between boots** when an iGPU is present. Always
  resolve the V620 by PCI id or address (the tools here do).
- Overriding a firmware SSDT replaces the iGPU's own methods with your copy, so
  expect possible `AE_NOT_FOUND` warnings on a headless box.
- If ACPI delivery doesn't work on your board, the remaining options are the
  **W6800 signed cross-flash** (permanent, −12 CUs) or a small **amdgpu
  source/DKMS patch** that forces `cap[0..3]` after the VBIOS is parsed.

> **Disclaimer.** This is an outline, not a copy-paste recipe. ACPI paths,
> initramfs handling and bootloader syntax vary by board and distro. Understand
> each step before booting it; a wrong PowerPlay table can wedge the SMU. An LLM
> such as [Claude](https://claude.ai) can help fit these steps to your hardware.
> Check its output against the linked kernel docs and source before you boot it.

## ⚠️ Warnings

1. **Never write `pp_features` or the sysfs `pp_table` file on this card.**
   Instant SMU wedge. In a passthrough VM only a **host reboot** recovers it (no
   FLR — VM restarts crash QEMU, GPU resets fail, bus resets don't help). On
   bare metal, a driver MODE1 reset has been reported to recover it in seconds
   ([issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2)); don't count on that.
2. `romfile=` is **per-VM config**. Move the card to another VM and the unlock
   silently disappears until you add it there too.
3. Re-dump and re-patch after any card firmware update. The script locates the
   table by signature, so it normally adapts to revisions on its own.
4. The VBIOS default core soft max is 2364 MHz (a card without the unlock has
   been seen sustaining ~2415 MHz on bare metal, so treat 2364 as a default, not
   a hardware maximum). The table allows 2650 MHz / 275 W. The V620 is a
   **passive** server card — don't raise limits without real airflow. Junction
   and VRAM temperatures report correctly; watch them.
5. **2600 MHz and above can fail silently under sustained load.** Reported on
   one card in [issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2): the memory clock collapses to 96 MHz while the
   GPU reads 99% busy at ~36 W. There is no error in dmesg, and it persists
   until a GPU reset, even after lowering the cap. 2650 MHz failed within 25 s;
   2600 MHz passed a short test and failed after ~2 min. 2585 MHz held for
   33 min, and the reporter runs 2575. Validate anything above the default under
   **sustained** load, and watch `pp_dpm_mclk` and power draw, not just a quick
   benchmark. `tools/v620` and `tools/odbench.sh` refuse 2600+ unless you
   explicitly opt in (`v620 core 2650 force`, `ALLOW_2600=1`).
6. Don't assume the V620 is `card0` / `dri/0`. With other GPUs (or an iGPU) a
   write aimed at `card0` can hit a different card.
7. You're running the silicon outside AMD's shipped configuration, at your own
   risk. Nothing here modifies the card permanently, but overheating hardware
   doesn't care why it's hot.

## Repo contents

| File | Purpose |
|------|---------|
| `make_odcaps_rom.py` | The 4-byte + checksum VBIOS patcher; `--power-floor` lowers the 232 W minimum |
| `tools/v620` | sysfs helper CLI for the unlocked cards: all V620s, or one with `-g` |
| `tools/v620-coreclk.service` | systemd unit that re-applies the core soft max at boot |
| `tools/odbench.sh` | TFLOPS-vs-clock-cap verification benchmark |

## Provenance

Worked out 2026-07-14 on a Proxmox 9.1 host (V620 → Ubuntu 24.04 VM). Two SMU
wedges and two host reboots were consumed so you don't have to.

Updated 2026-12. The unlock was re-verified on a newer stack with two cards.
Also: multi-card tooling, the persistence unit, corrected clock-sensor notes,
and the baremetal section rewritten after users showed the VFCT route can't
work and the ATRM route does ([issue #2](https://github.com/Tamalero/amd-v620-soft-unlock/issues/2), [issue #3](https://github.com/Tamalero/amd-v620-soft-unlock/issues/3)).
