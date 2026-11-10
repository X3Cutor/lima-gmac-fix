# lima-gmac-fix

Gigabit Ethernet fix for the **Lima Ultra / P2-HD (Rockchip RK3229)** running
Armbian `rk322x-box`.

The generic `rk322x-box` image is built for a box with an **internal RMII PHY**.
The Lima has an **external Realtek RTL8211E on RGMII**, so the stock device tree
and the boot loader both leave Ethernet unusable. U-Boot also sets
`GRF_CON_MUX` bit 15 during its network probe, which routes the MAC's MDIO bus
to the non-existent internal PHY and hides the RTL8211E; OP-TEE blocks Linux
from clearing that register, so the clear has to run from the boot script.
Finally, the RTL8211E reset line (`GPIO2_D0`, global GPIO 88, active low) is
left asserted at power-on, so the PHY never answers until the generated DTB
pulses it during the MDIO probe.

This repository contains a small, idempotent fixer, the boot-time and package
hooks that keep it applied across kernel/DTB/BSP updates, a known-good fallback
DTB, and full documentation.

## Quick start

On a freshly flashed Armbian `rk322x-box` system, as root:

```sh
apt-get update
apt-get install -y device-tree-compiler u-boot-tools

# copy this directory to the board (USB, scp, or serial), then:
chmod +x install.sh
./install.sh
reboot
```

Verify:

```sh
cat /sys/class/net/end0/speed          # 1000
cat /sys/class/net/end0/phydev/phy_id  # 0x001cc915
ip -br addr show end0
ping -c 3 1.1.1.1
```

## Contents

| File | Purpose |
| --- | --- |
| `install.sh` | One-shot installer for the whole bundle |
| `lima-gmac-fix` | Idempotent fixer: generates the board DTB (RGMII, CPLL clock, PHY reset), points `armbianEnv.txt` at it, ensures the GRF clear is in `boot.scr` |
| `rk322x-box-rgmii-intclk.dtb` | Known-good fallback DTB |
| `99lima-gmac-fix` | apt `DPkg::Post-Invoke` hook (survives package updates) |
| `zz-lima-gmac-fix` | Kernel `postinst.d` hook |
| `lima-gmac-fix.service` | Boot-time systemd oneshot |
| `LIMA-ETHERNET-FIX.md` | Root cause, manual procedure, verification, rollback |
| `SHA256SUMS` | Checksums for the bundle |

## Documentation

See **[LIMA-ETHERNET-FIX.md](LIMA-ETHERNET-FIX.md)** for:

- the full root cause (wrong DTB + U-Boot `GRF_CON_MUX` bit + PHY reset line),
- the manual `fdtput` / `mkimage` procedure,
- how the persistence layer works across updates,
- verification commands,
- rollback instructions.

## Update resilience

Three layers keep the fix in place:

1. `DPkg::Post-Invoke` runs the fixer after every apt/dpkg transaction.
2. `/etc/kernel/postinst.d/zz-lima-gmac-fix` runs after kernel installs.
3. `lima-gmac-fix.service` re-asserts the configuration at every boot.

For each new kernel the fixer regenerates the board DTB from that kernel's own
`rk322x-box.dtb`, falling back to the stored known-good DTB if generation
fails. DTB and `boot.scr` replacements are atomic (temp file + rename), so a
power loss cannot leave a truncated file that would stop U-Boot from booting.

U-Boot's ext4 reader **does not replay the filesystem journal**. After an
unclean power cut it can therefore see the previous directory entries, which
may point at an inode that Linux has already freed and reused — for example
resolving `/boot/armbianEnv.txt` to an unrelated file. The fixer protects
against this by keeping a hard link to each file it replaces, then forcing an
ext4 checkpoint with `fsfreeze -f / && fsfreeze -u /` before dropping those
links. It only does this when it actually changed something, so a normal boot
is write-free. As a second line of defence, `boot.cmd` falls back to
`root=PARTUUID=…` and the generated DTB when `armbianEnv.txt` cannot be read.
See [LIMA-ETHERNET-FIX.md](LIMA-ETHERNET-FIX.md#crash-safe-writes-and-the-uboot-journal-limitation)
for the failure mode and recovery procedure.

## Tested on

- Lima Ultra / P2-HD, RK3229, 512 MB RAM, 8 GB eMMC
- Armbian community 26.11.0-trunk.126 (Trixie), kernel `6.18.62-current-rockchip`, armv7l
- External RTL8211E, RGMII, 1 Gbit/s
- 20-phase cold power-cut matrix: boot-phase cuts from 1 s to 24 s,
  double and rapid cycles, a cut during a direct-I/O eMMC write, DTB
  regeneration during boot, a cut immediately after a checkpointed update,
  and an unreadable `armbianEnv.txt` booting through the PARTUUID fallback

No warranty. Use at your own risk.
