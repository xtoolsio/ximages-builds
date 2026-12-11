#!/usr/bin/env bash
# Runs inside the image (chroot). Keeps the network out of the initrd.
#
# The Ubuntu 26.04 cloud image builds its initrd with dracut, which includes
# the systemd-networkd module. With no ip= on the kernel command line that
# module brings every card up by DHCP before the real system starts, so
# cloud-init cannot rename the card to the name in the hypervisor's network
# config and the VM's assigned address is configured only minutes later.
#
# The image boots from its local disk and needs no network before it mounts
# root. This applies dracut's own "no-network" setting (plus dyn-netconf, from
# Ubuntu's cloud-initramfs-dyn-netconf package, which only exists to pull
# systemd-networkd into the initrd) as a persistent config,
# so initrds built later (kernel updates) leave the network out too, and
# rebuilds the initrd of every installed kernel now.
set -euo pipefail

cat >/etc/dracut.conf.d/90-ximages-no-network.conf <<'EOF'
# Added by the xImages build (github.com/xtoolsio/ximages-builds).
# The network is configured by cloud-init in the running system, not in the
# initrd: an initrd that brings a card up stops cloud-init renaming it.
omit_dracutmodules+=" dyn-netconf net-lib systemd-networkd "
EOF

built=0
for moddir in /lib/modules/*; do
  kver="$(basename "$moddir")"
  [ -f "/boot/vmlinuz-$kver" ] || continue
  dracut --force --kver "$kver" "/boot/initrd.img-$kver"
  built=$((built + 1))
done
[ "$built" -gt 0 ] || { echo "no kernel found to rebuild an initrd for" >&2; exit 1; }
