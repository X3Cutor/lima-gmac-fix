# Lima Ultra (RK3229) — Gigabit Ethernet fix for Armbian `rk322x-box`

Board: Lima P2-HD / Ultra, Rockchip RK3229, external Realtek **RTL8211E** PHY
on **RGMII**, advertised 1 Gbit/s.
Tested system: Armbian community 26.11.0-trunk.126 (Trixie),
kernel `6.18.62-current-rockchip`, armv7l.
(First developed on 26.11.0-trunk.120, kernel `6.18.60-current-rockchip`.)

This document describes the problem, the fix, the installed persistence layer,
how to apply the fix to any future Armbian `rk322x-box` system, and how to
verify or roll it back.

---

## 1. Symptom

The generic Armbian `rk322x-box` image boots, but Ethernet never comes up:

* U-Boot prints `Could not get PHY for ethernet@30200000: addr -1`.
* Linux may have `end0`/`eth0` with no carrier, or no Ethernet interface at all
  when the MDIO scan finds no PHY.
* `dmesg` shows no `Link is Up` for `rk_gmac-dwmac`.
* Sometimes the MDIO bus shows only `unbound` PHY devices, or no devices.

The generic image is written for a different RK322x box variant that uses an
**internal RMII PHY**. The Lima Ultra uses an **external RTL8211E on RGMII**,
so the stock device tree and the boot loader both misconfigure the MAC. The
PHY's reset line is also left asserted, which keeps it invisible entirely.

---

## 2. Root cause (three independent problems)

### 2.1 Wrong device tree

The packaged `rk322x-box.dtb` describes the internal PHY:

```
/ethernet@30200000
    phy-mode        = "rmii"
    phy-handle      = <internal PHY>
    assigned-clocks = <CRU SCLK_MAC_SRC>       # 50 MHz
    assigned-clock-rates = <50000000>
```

The Lima needs:

```
    phy-mode        = "rgmii"
    # no phy-handle: let the MAC scan the MDIO bus for the RTL8211E
    clock_in_out    = "output"
    assigned-clocks = <CRU SCLK_MAC_SRC>, <CRU SCLK_MAC>
    assigned-clock-parents = <CRU PLL_CPLL>, <CRU SCLK_MAC_SRC>
    assigned-clock-rates = <125000000>, <125000000>
    pinctrl-0       = <&rgmii_pins>
    tx_delay        = <0x30>
    rx_delay        = <0x10>
```

### 2.2 U-Boot hides the external PHY

During its network probe U-Boot sets **`GRF_CON_MUX` bit 15**
(`GMAC_INTEGRATED_PHY`) in the GRF register at physical address
`0x11000050`. That bit routes the MAC's MDIO bus to the non-existent internal
PHY, so the RTL8211E at MDIO address 0 is invisible.

The register is protected by OP-TEE on this board: reads of `/dev/mem` work,
but **writes fail** (`SIGBUS` on mmap, `EADDRNOTAVAIL` on pwrite). The bit can
only be cleared from the boot loader, immediately before the kernel is started.
A hiword-masked write clears bit 15:

```
mw.l 0x11000050 0x80000000
```

Observed transition: `0x8116` → `0x0116`.

Every `boot` / `bootflow scan` in U-Boot re-runs the network probe and sets the
bit again, so the clear must be part of `/boot/boot.scr`, just before `bootz`.

### 2.3 PHY reset line is held asserted

The RTL8211E's reset input is wired to **`GPIO2_D0`** — GPIO bank 2, pin 24,
global **GPIO 88** — and is **active low**. After power-on nothing drives that
pin, so it floats/reads low and the PHY stays in reset. The MDIO scan then sees
no device at all, which is why merely fixing the mux and the DTB is not enough.

The 6.18 `stmmac` driver supports the standard `snps,reset-gpios` binding. When
the MDIO bus has no explicit `phy-handle`/`mdio` node (the legacy-scan path the
Lima uses), the driver runs this sequence on every probe:

1. assert reset (logical 1 → physical low),
2. wait `snps,reset-delays-us[1]`,
3. deassert reset (logical 0 → physical high),
4. wait `snps,reset-delays-us[2]`.

The generated DTB therefore contains:

```
snps,reset-gpios     = <&gpio2 24 GPIO_ACTIVE_LOW>
snps,reset-delays-us = <0 10000 1000000>
```

This makes the kernel pulse the PHY reset at every boot; no manual
`/sys/class/gpio` poking is needed. The old `snps,reset-gpio` /
`snps,reset-active-low` properties are removed from the generated DTB because
current kernels no longer parse them.

---

## 3. Installed files

| Path | Purpose |
| --- | --- |
| `/usr/local/sbin/lima-gmac-fix` | Idempotent fixer: regenerates the board DTB (RGMII, CPLL clock, PHY reset), points `armbianEnv.txt` at it, ensures the GRF clear is in the boot script. |
| `/usr/local/share/lima-gmac/rk322x-box-rgmii-intclk.dtb` | Known-good fallback DTB (includes `snps,reset-gpios`), used if regeneration from a future base DTB fails. |
| `/boot/dtb-<version>/rk322x-box-rgmii-intclk.dtb` | Generated board DTB for the running kernel. |
| `/boot/boot.cmd` | Contains `mw.l 0x11000050 0x80000000` immediately before `bootz`, plus a fallback that uses `root=PARTUUID=…` and the generated DTB if `armbianEnv.txt` cannot be read. |
| `/boot/boot.scr` | Compiled `boot.cmd` (what U-Boot actually executes). |
| `/boot/armbianEnv.txt` | Contains `fdtfile=rk322x-box-rgmii-intclk.dtb`. |
| `/etc/apt/apt.conf.d/99lima-gmac-fix` | `DPkg::Post-Invoke` hook, runs the fixer after every package operation. |
| `/etc/kernel/postinst.d/zz-lima-gmac-fix` | Kernel post-install hook. |
| `/etc/systemd/system/lima-gmac-fix.service` | Boot-time oneshot that re-asserts the configuration. |

Original boot files are backed up as `/boot/boot.cmd.orig` and
`/boot/boot.scr.orig` (created during the initial manual fix, if present).

---

## 4. Applying the fix to a fresh system

Prerequisites on the target:

```
apt-get update
apt-get install -y device-tree-compiler u-boot-tools
```

This directory is a complete bundle. Copy it to the target (USB stick, `scp`
once networking works, or over the serial console) and run:

```
chmod +x install.sh
./install.sh
reboot
```

`install.sh` installs the fixer, the fallback DTB, the apt/kernel hooks and the
systemd unit, runs the fixer once, and enables the boot service. It is
idempotent and safe to re-run.

Or install the pieces manually:

```
install -m 0755 lima-gmac-fix /usr/local/sbin/lima-gmac-fix
install -d -m 0755 /usr/local/share/lima-gmac
install -m 0644 rk322x-box-rgmii-intclk.dtb \
        /usr/local/share/lima-gmac/rk322x-box-rgmii-intclk.dtb
install -m 0644 99lima-gmac-fix /etc/apt/apt.conf.d/99lima-gmac-fix
install -m 0755 zz-lima-gmac-fix /etc/kernel/postinst.d/zz-lima-gmac-fix
install -m 0644 lima-gmac-fix.service \
        /etc/systemd/system/lima-gmac-fix.service
install -m 0644 LIMA-ETHERNET-FIX.md /root/LIMA-ETHERNET-FIX.md
/usr/local/sbin/lima-gmac-fix
systemctl daemon-reload
systemctl enable lima-gmac-fix.service
reboot
```

The fallback DTB is optional: the fixer can generate the board DTB from the
kernel's own `rk322x-box.dtb` as long as `fdtget`/`fdtput` are available. Keep
the fallback anyway — it makes recovery possible if a future base DTB changes
shape.

### Manual equivalent (reference only)

If you need to do it by hand on a new kernel:

```
BASE=/boot/dtb/rk322x-box.dtb
OUT=/boot/dtb/rk322x-box-rgmii-intclk.dtb
cp "$BASE" "$OUT"

CRU=$(fdtget -t x "$OUT" /clock-controller@110e0000 phandle)
RGMII=$(fdtget -t x "$OUT" /pinctrl/gmac/rgmii-pins phandle)
GPIO2=$(fdtget -t x "$OUT" /pinctrl/gpio@11130000 phandle)

fdtput -t s "$OUT" /ethernet@30200000 phy-mode rgmii
fdtput -t s "$OUT" /ethernet@30200000 clock_in_out output
fdtput -t x "$OUT" /ethernet@30200000 assigned-clocks \
       "$CRU" 0x7c "$CRU" 0x7e
fdtput -t x "$OUT" /ethernet@30200000 assigned-clock-parents \
       "$CRU" 0x03 "$CRU" 0x7c
fdtput -t x "$OUT" /ethernet@30200000 assigned-clock-rates \
       0x7735940 0x7735940
fdtput -t s "$OUT" /ethernet@30200000 pinctrl-names default
fdtput -t x "$OUT" /ethernet@30200000 pinctrl-0 "$RGMII"
fdtput -t x "$OUT" /ethernet@30200000 tx_delay 0x30
fdtput -t x "$OUT" /ethernet@30200000 rx_delay 0x10
fdtput -t x "$OUT" /ethernet@30200000 snps,reset-gpios \
       "$GPIO2" 0x18 0x1
fdtput -t x "$OUT" /ethernet@30200000 snps,reset-delays-us \
       0x0 0x2710 0xf4240
fdtput -d "$OUT" /ethernet@30200000 phy-handle
fdtput -d "$OUT" /ethernet@30200000 snps,reset-gpio
fdtput -d "$OUT" /ethernet@30200000 snps,reset-active-low
fdtput -r "$OUT" /ethernet@30200000/mdio
```

> **Important:** `fdtput -t x` parses its input as **hexadecimal**.
> The 125 MHz rate must be written as `0x7735940`, not decimal `125000000`.
> GPIO2 pin 24 is therefore `0x18`, and `GPIO_ACTIVE_LOW` is `1`.

Then edit `/boot/armbianEnv.txt`:

```
fdtfile=rk322x-box-rgmii-intclk.dtb
```

And add the write to `/boot/boot.cmd` immediately before `bootz`:

```
mw.l 0x11000050 0x80000000
bootz ${kernel_addr_r} ${ramdisk_addr_r} ${fdt_addr_r}
```

Recompile it:

```
mkimage -C none -A arm -T script -d /boot/boot.cmd /boot/boot.scr
```

Reboot. `/boot` is ext4 on this system, so symlinks and normal files work.

---

## 5. Verification

After reboot:

```
dmesg | grep -iE 'attached PHY|Link is Up|Generic PHY' | tail
cat /sys/class/net/end0/phydev/phy_id      # expect 0x001cc915 (RTL8211E)
cat /sys/class/net/end0/speed              # expect 1000
ip -br addr show end0                      # expect a DHCP address
ping -c 3 1.1.1.1
```

A correct boot shows:

```
mdio_bus stmmac-0:00: attached PHY driver [Generic PHY]
rk_gmac-dwmac 30200000.ethernet end0: PHY [stmmac-0:00] driver [Generic PHY]
rk_gmac-dwmac 30200000.ethernet end0: Link is Up - 1Gbps/Full - flow control rx/tx
```

Check the boot-time pieces:

```
grep -n 11000050 /boot/boot.cmd
grep -a -c 11000050 /boot/boot.scr      # expect 1
grep -a -c 'lima-gmac: fallback' /boot/boot.scr   # expect 1
grep ^fdtfile /boot/armbianEnv.txt
fdtget -t s /boot/dtb/rk322x-box-rgmii-intclk.dtb /ethernet@30200000 phy-mode
fdtget -t x /boot/dtb/rk322x-box-rgmii-intclk.dtb /ethernet@30200000 snps,reset-gpios
fdtget -t x /boot/dtb/rk322x-box-rgmii-intclk.dtb /ethernet@30200000 snps,reset-delays-us
systemctl status lima-gmac-fix.service --no-pager

# expect (gpio2 phandle may differ on another kernel):
#   66 18 1
#   0 2710 f4240
```

The reset line must not be claimed by a leftover manual export. Check:

```
ls /sys/class/gpio/            # gpio88 should not be listed
```

Run the fixer manually at any time; it is safe and idempotent:

```
/usr/local/sbin/lima-gmac-fix
```

---

## 6. Surviving system updates

Three layers keep the fix in place:

1. **`DPkg::Post-Invoke`** (`/etc/apt/apt.conf.d/99lima-gmac-fix`)
   runs the fixer after every apt/dpkg transaction. This is the catch-all for
   `linux-dtb`, `linux-image`, `armbian-bsp-cli-rk322x-box-*` and anything else
   that changes `/boot`.

2. **`/etc/kernel/postinst.d/zz-lima-gmac-fix`**
   runs after a kernel image is configured, in case a kernel package is
   installed outside a normal apt transaction.

3. **`lima-gmac-fix.service`**
   runs at every boot and re-asserts the configuration, so an interrupted or
   unusual upgrade still leaves the next boot correct.

For each new kernel the fixer:

* finds the current DTB directory (following `/boot/dtb`, falling back to the
  highest `/boot/dtb-*`),
* regenerates `rk322x-box-rgmii-intclk.dtb` from that kernel's own
  `rk322x-box.dtb`, including `snps,reset-gpios` for the RTL8211E reset line,
* validates the regenerated DTB (RGMII mode, CPLL 125 MHz clock, reset GPIO and
  delays) before installing it,
* falls back to the stored known-good DTB if generation or validation fails,
* re-points `fdtfile=` in `/boot/armbianEnv.txt`,
* adds the `GRF` clear to `/boot/boot.cmd`, adds the `PARTUUID`/generated-DTB
  fallback for an unreadable `armbianEnv.txt`, and recompiles `/boot/boot.scr`
  when needed, and also patches the packaged template
  `/usr/share/armbian/boot.cmd` so a forced BSP bootstrap keeps the fix.

The script never fails a package transaction: it warns and exits 0.

### Crash-safe writes and the U-Boot journal limitation

The fixer replaces the DTB, `boot.cmd` and `boot.scr` by writing a temporary
file in the same directory, syncing it, and renaming it over the target. A
power cut during an update therefore leaves either the previous complete file
or the new complete file — never a truncated one. Concurrent runs (boot
service, apt hook, kernel hook) are serialised with `flock`, stale temporary
files are removed on the next run, and identical output is not rewritten, so a
normal boot performs no writes to `/boot` at all.

This matters on a board without a battery-backed clock or a controlled
shutdown: an earlier revision used `install` directly on the destination, so
pulling power at the wrong moment could leave a zero-length
`rk322x-box-rgmii-intclk.dtb`. U-Boot then failed with `FDT_ERR_BADMAGIC` and
stopped at the `=>` prompt instead of booting Linux.

Atomic replacement alone is not sufficient on ext4, because **U-Boot's ext4
reader cannot replay the filesystem journal**. If power is lost before the
journal has been checkpointed, U-Boot reads the *previous* directory state.
That is normally harmless, but the files replaced by the fixer are unlinked by
the rename; Linux may immediately reuse their inodes for unrelated files. A
stale directory entry then points at the wrong data. Observed symptoms are:

* `Failed to load '/boot/dtb/…dtb'` or `FDT_ERR_BADMAGIC`,
* `Read outside partition`,
* an apparently unreadable `armbianEnv.txt` (in one case U-Boot loaded 493
  bytes of an unrelated `/etc/logrotate.conf` instead), leaving the default
  `root=/dev/mmcblk0p1` and `fdtfile=rk322x-box.dtb`,
* stopping at the `=>` prompt.

The fixer therefore makes each replacement crash-safe at two levels:

1. Before the rename it creates a hard link to the old inode
   (`.lima-gmac.prev.<name>` in the same directory). Even if the old directory
   entry is still the only one U-Boot sees, its inode is still allocated and
   still contains the previous complete file.
2. After all writes it flushes and forces an ext4 checkpoint with
   `sync; fsfreeze -f /; fsfreeze -u /`. Only if the checkpoint succeeds does it
   remove the previous-file links. If the freeze fails, the links are kept and
   the next run retries the checkpoint.

This only happens when something actually changed; a boot where the DTB,
`armbianEnv.txt` and boot script are already correct is write-free, which also
keeps eMMC wear down. The same `fsfreeze` sequence must be used after any
manual write to `/boot`, otherwise a power cut can expose the journal problem.

### Fallback when `armbianEnv.txt` is unreadable

`boot.cmd`/`boot.scr` contain an additional safety net immediately before the
`bootargs` are assembled:

```
# lima-gmac: fallback if armbianEnv.txt could not be read
if test -n "${partuuid}" && test "${rootdev}" = "/dev/mmcblk0p1"; then
	setenv rootdev "PARTUUID=${partuuid}"
fi
if test -e ${devtype} ${devnum} ${prefix}dtb/rk322x-box-rgmii-intclk.dtb; then
	setenv fdtfile "rk322x-box-rgmii-intclk.dtb"
fi
```

If U-Boot could not read `armbianEnv.txt` (or read a stale/unrelated file), it
keeps its built-in `rootdev=/dev/mmcblk0p1`; the block above then switches to
the partition's `PARTUUID` and selects the generated DTB if it exists. The
board still boots with working Ethernet even in that degraded state. The
fallback is idempotent and is only inserted once.

### Recovery if the board stops at `=>`

First check whether autoboot was simply interrupted. `bootdelay=1` means any
serial traffic during power-on stops the countdown; in that case `boot` at the
prompt continues normally.

If `bootflow scan` reports `Failed to load '/boot/dtb/...dtb'`,
`FDT_ERR_BADMAGIC` or `Read outside partition`, boot once with the known-good
DTB from another DTB directory (or the stored fallback on the root filesystem):

```
load mmc 1:1 ${ramdisk_addr_r} /boot/uInitrd
load mmc 1:1 ${kernel_addr_r} /boot/zImage
load mmc 1:1 ${fdt_addr_r} /boot/dtb-<other-version>/rk322x-box-rgmii-intclk.dtb
fdt addr ${fdt_addr_r}
fdt resize 65536
load mmc 1:1 ${load_addr} /boot/dtb/overlay/rk322x-fixup.scr
source ${load_addr}
mw.l 0x11000050 0x80000000
bootz ${kernel_addr_r} ${ramdisk_addr_r} ${fdt_addr_r}
```

If no usable DTB exists in `/boot`, use `root=/dev/mmcblk0p1` with the stock
`rk322x-box.dtb`; Ethernet will not work until the fix is restored, but the
system is reachable for repair.

Once Linux is up, repair the boot filesystem from authoritative copies:

```
# 1. Restore the packaged base DTB (never the possibly-stale test backup).
cp -f /usr/lib/linux-image-$(uname -r)/rk322x-box.dtb \
      /boot/dtb/.base.dtb
sync /boot/dtb/.base.dtb
mv -f /boot/dtb/.base.dtb /boot/dtb/rk322x-box.dtb

# 2. If armbianEnv.txt is wrong, restore it from your backup.
#    cp -f /root/lima-hardening-backup/armbianEnv.txt /boot/armbianEnv.txt

# 3. Regenerate everything and force a journal checkpoint.
/usr/local/sbin/lima-gmac-fix
sync
fsfreeze -f / && fsfreeze -u /

# 4. Verify before rebooting.
sha256sum /boot/dtb/rk322x-box.dtb
fdtget -t s /boot/dtb/rk322x-box-rgmii-intclk.dtb /ethernet@30200000 phy-mode
grep ^fdtfile /boot/armbianEnv.txt
```

Reboot and confirm the board reaches Linux without serial interaction. The
fixer recreates the custom DTB atomically and the boot service re-asserts the
configuration on the next boot.

### After a kernel / DTB upgrade

Reboot, then repeat the verification in section 5. The board DTB is rebuilt
automatically from the new base DTB; you should not need to do anything else.

If a future base DTB changes the GMAC node name, clock layout or pin groups,
the fixer will fall back to the stored known-good DTB and print a warning. In
that case update the transform in `/usr/local/sbin/lima-gmac-fix` (see section
4) and refresh the fallback DTB.

---

## 7. Rollback

To go back to the stock device tree (Ethernet will stop working on the Lima):

```
sed -i 's|^fdtfile=.*|fdtfile=rk322x-box.dtb|' /boot/armbianEnv.txt
```

To also remove the GRF clear:

```
cp -f /boot/boot.cmd.orig /boot/boot.cmd
cp -f /boot/boot.scr.orig /boot/boot.scr
# If no backups exist, delete the "mw.l 0x11000050 0x80000000" line
# from /boot/boot.cmd and recompile:
mkimage -C none -A arm -T script -d /boot/boot.cmd /boot/boot.scr
```

Optionally disable the persistence layer:

```
systemctl disable --now lima-gmac-fix.service
rm -f /etc/systemd/system/lima-gmac-fix.service
rm -f /etc/apt/apt.conf.d/99lima-gmac-fix
rm -f /etc/kernel/postinst.d/zz-lima-gmac-fix
systemctl daemon-reload
```

Then reboot.

---

## 8. Notes and gotchas

* Do **not** force-bind a generic PHY or patch the kernel PHY driver. The
  problem is a wrong DTB, a U-Boot register write, and an undriven PHY reset
  line — not a driver bug.
* The RTL8211E reset line is GPIO 88 (`GPIO2_D0`) and is active low. Do not
  leave a manual `echo 88 > /sys/class/gpio/export` in place: the kernel's
  GPIO request will then fail and the DTB reset sequence cannot toggle the
  pin. Unexport it before rebooting.
* Linux cannot clear `GRF_CON_MUX` itself on this board (OP-TEE blocks the
  write); the clear must be in the U-Boot boot script.
* U-Boot re-sets the mux bit on every boot attempt, so the clear must be the
  last thing before `bootz`.
* `fdtput -t x` reads numbers as hex.
* `/boot` is ext4, which is why the `uInitrd` symlink and custom DTB files work
  normally.
* U-Boot cannot replay the ext4 journal. Do not write files under `/boot` and
  pull power without an `fsfreeze` checkpoint; use the fixer, which does this
  automatically, or run `sync; fsfreeze -f /; fsfreeze -u /` yourself.
* If U-Boot reports `FDT_ERR_BADMAGIC`, `Read outside partition` or a
  nonsensical `armbianEnv.txt`, suspect an unreplayed journal and follow the
  recovery procedure in section 6.
* The RTL8211E is handled by the generic PHY driver; that is expected and fine.
* `/tmp` is tmpfs on the target and is cleared on reboot.
* MAC address is provided by U-Boot (`ethaddr`), currently
  `3e:88:98:c9:33:5c`. Set a stable MAC in U-Boot if you need one.

---

## 9. Quick reference

```
# Re-apply the fix now
/usr/local/sbin/lima-gmac-fix

# What the fixer did / where it is
ls -l /boot/dtb-*/rk322x-box-rgmii-intclk.dtb
grep ^fdtfile /boot/armbianEnv.txt
grep -n 11000050 /boot/boot.cmd
grep -a -c 'lima-gmac: fallback' /boot/boot.scr
fdtget -t x /boot/dtb/rk322x-box-rgmii-intclk.dtb /ethernet@30200000 snps,reset-gpios

# Force an ext4 checkpoint after any manual /boot write
sync; fsfreeze -f / && fsfreeze -u /

# Health
cat /sys/class/net/end0/speed
cat /sys/class/net/end0/phydev/phy_id
ip -br addr show end0
ping -c 3 1.1.1.1
```
