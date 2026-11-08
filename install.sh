#!/bin/sh
# Install the Lima Ultra (RK3229) gigabit Ethernet fix on an Armbian
# rk322x-box system.  Run as root from the directory containing this bundle.
#
#   ./install.sh
#
# Idempotent: safe to re-run after updates.

set -e

[ "$(id -u)" = 0 ] || { echo "error: run as root" >&2; exit 1; }

cd "$(dirname "$0")" || exit 1

for t in fdtget fdtput mkimage install systemctl; do
	if ! command -v "$t" >/dev/null 2>&1; then
		echo "error: '$t' not found. Install:" >&2
		echo "  apt-get update && apt-get install -y device-tree-compiler u-boot-tools" >&2
		exit 1
	fi
done

install -m 0755 lima-gmac-fix /usr/local/sbin/lima-gmac-fix
install -d -m 0755 /usr/local/share/lima-gmac
install -m 0644 rk322x-box-rgmii-intclk.dtb \
	/usr/local/share/lima-gmac/rk322x-box-rgmii-intclk.dtb

install -m 0644 99lima-gmac-fix /etc/apt/apt.conf.d/99lima-gmac-fix
install -m 0755 zz-lima-gmac-fix /etc/kernel/postinst.d/zz-lima-gmac-fix
install -m 0644 lima-gmac-fix.service /etc/systemd/system/lima-gmac-fix.service
# Avoid "same file" when the bundle is unpacked in /root.
if [ "$(readlink -f LIMA-ETHERNET-FIX.md)" != "$(readlink -f /root/LIMA-ETHERNET-FIX.md)" ]; then
	install -m 0644 LIMA-ETHERNET-FIX.md /root/LIMA-ETHERNET-FIX.md
fi

/usr/local/sbin/lima-gmac-fix

systemctl daemon-reload
systemctl enable lima-gmac-fix.service

echo
echo "Installed. Reboot, then verify:"
echo "  cat /sys/class/net/end0/speed          # expect 1000"
echo "  cat /sys/class/net/end0/phydev/phy_id  # expect 0x001cc915"
echo "  ip -br addr show end0"
