#!/usr/bin/env bash
# Runs one customising script inside a cloud image, offline: the image is
# attached with qemu-nbd, its filesystems mounted as its fstab lays them out,
# and the script run in a chroot. Nothing is booted and nothing is downloaded
# into the image.
#
# Usage: sudo scripts/customize-image.sh <image.qcow2> <customize/script.sh>
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <image.qcow2> <customize-script>" >&2; exit 2; }
image="$1" script="$2"
[ -f "$script" ] || { echo "no such customising script: $script" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/image-lib.sh
. "$here/image-lib.sh"

mnt="$(mktemp -d)"
trap 'image_umount; rmdir "$mnt"' EXIT
image_mount "$image" "$mnt" rw
image_bind_kernel_fs

# /tmp in the chroot is a scratch tmpfs (image-lib), so the script leaves no
# copy of itself in the image.
cp "$script" "$mnt/tmp/customize.sh"
echo "running $script in $image"
chroot "$mnt" /bin/bash /tmp/customize.sh
