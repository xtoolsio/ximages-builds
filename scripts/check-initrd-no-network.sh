#!/usr/bin/env bash
# Fails when any initrd in the image can configure the network.
#
# Why: an initrd that brings a card up by DHCP (dracut's systemd-networkd
# module writes /run/systemd/network/zzzz-dracut-default.network, matching
# every card) leaves the card up and configured when the real system starts.
# cloud-init then cannot rename the card to the name in the network config
# the hypervisor gives it ("Error renaming ... busy"), so the VM's assigned
# address is not configured until something restarts its network, minutes
# later. A cloud image boots from local disk and needs no network in its
# initrd.
#
# Usage: sudo scripts/check-initrd-no-network.sh <image.qcow2>
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: $0 <image.qcow2>" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/image-lib.sh
. "$here/image-lib.sh"

mnt="$(mktemp -d)"
trap 'image_umount; rmdir "$mnt"' EXIT
image_mount "$1" "$mnt" ro
image_bind_kernel_fs

found=0 bad=0
for initrd in "$mnt"/boot/initrd.img-*; do
  [ -f "$initrd" ] && [ ! -L "$initrd" ] || continue
  found=1
  name="/boot/$(basename "$initrd")"
  # The image's own lsinitrd reads its own initrd format.
  listing="$(chroot "$mnt" lsinitrd "$name")"
  modules="$(chroot "$mnt" lsinitrd --mod "$name" 2>/dev/null || true)"
  problems=()
  grep -qE '(^|/)systemd-networkd$' <<<"$listing" && problems+=("contains systemd-networkd")
  grep -qE 'dracut-default\.network$' <<<"$listing" && problems+=("contains dracut-default.network")
  grep -qxE 'systemd-networkd|network-manager|connman|network-legacy|net-lib' <<<"$modules" &&
    problems+=("includes network module(s): $(grep -xE 'systemd-networkd|network-manager|connman|network-legacy|net-lib' <<<"$modules" | tr '\n' ' ')")
  if [ ${#problems[@]} -eq 0 ]; then
    echo "ok   $name: no network configuration in the initrd"
  else
    bad=1
    for p in "${problems[@]}"; do echo "FAIL $name: $p"; done
  fi
done

[ "$found" -eq 1 ] || { echo "FAIL no initrd found under /boot"; exit 1; }
exit "$bad"
