# Shared helpers: attach a qcow2 cloud image with qemu-nbd and mount its
# filesystems the way the image's own /etc/fstab lays them out (root, then
# /boot and /boot/efi when they are separate partitions, as on Ubuntu 26.04).
#
# Source it, then:
#   image_mount <qcow2> <mountpoint> ro|rw
#   image_umount
# Needs root, qemu-utils, util-linux (blkid) and the nbd kernel module.

IMG_NBD="${IMG_NBD:-/dev/nbd0}"
IMG_MNT=""
IMG_MOUNTS=()

# Partition device nodes can be missing where udev does not run (containers);
# create them from sysfs so the script works the same in CI and locally.
_image_partition_nodes() {
  local dev p n
  dev="$(basename "$IMG_NBD")"
  for p in /sys/block/"$dev"/"$dev"p*; do
    [ -e "$p/dev" ] || continue
    n="$(basename "$p")"
    [ -e "/dev/$n" ] || mknod "/dev/$n" b "$(cut -d: -f1 "$p/dev")" "$(cut -d: -f2 "$p/dev")"
  done
}

# Echo the partition of the attached image whose filesystem label is $1.
_image_part_by_label() {
  local p
  for p in "$IMG_NBD"p*; do
    [ "$(blkid -o value -s LABEL "$p" 2>/dev/null)" = "$1" ] && { echo "$p"; return 0; }
  done
  return 1
}

_image_mount_one() { # <device> <dir> <ro|rw>
  mkdir -p "$2"
  mount -o "$3" "$1" "$2"
  IMG_MOUNTS+=("$2")
}

image_mount() { # <qcow2> <mountpoint> <ro|rw>
  local qcow2="$1" mnt="$2" mode="$3" ro_flag="" root="" p spec dir label
  [ "$mode" = ro ] && ro_flag="--read-only"
  modprobe nbd max_part=16 2>/dev/null || true
  qemu-nbd $ro_flag --connect="$IMG_NBD" "$qcow2"
  for _ in $(seq 1 20); do
    partprobe "$IMG_NBD" 2>/dev/null || true
    _image_partition_nodes
    ls "$IMG_NBD"p* >/dev/null 2>&1 && break
    sleep 0.5
  done
  IMG_MNT="$mnt"

  # Root: the partition that holds an /etc/fstab.
  for p in "$IMG_NBD"p*; do
    mkdir -p "$mnt"
    if mount -o ro "$p" "$mnt" 2>/dev/null; then
      if [ -f "$mnt/etc/fstab" ]; then root="$p"; fi
      umount "$mnt"
      [ -n "$root" ] && break
    fi
  done
  [ -n "$root" ] || { echo "image_mount: no root filesystem found in $qcow2" >&2; return 1; }
  _image_mount_one "$root" "$mnt" "$mode"

  # Then /boot and /boot/efi, in that order, when fstab names them by label.
  for dir in /boot /boot/efi; do
    spec="$(awk -v d="$dir" '$1 !~ /^#/ && $2 == d {print $1}' "$mnt/etc/fstab")"
    case "$spec" in
      LABEL=*)
        label="${spec#LABEL=}"
        p="$(_image_part_by_label "$label")" || { echo "image_mount: $dir partition $label not found" >&2; return 1; }
        _image_mount_one "$p" "$mnt$dir" "$mode" ;;
      "") ;;
      *) echo "image_mount: $dir is '$spec'; only LABEL= is supported" >&2; return 1 ;;
    esac
  done
}

# Bind the host's kernel filesystems so commands can run in a chroot.
image_bind_kernel_fs() {
  local d
  for d in dev dev/pts proc sys; do
    mkdir -p "$IMG_MNT/$d"
    mount --bind "/$d" "$IMG_MNT/$d"
    IMG_MOUNTS+=("$IMG_MNT/$d")
  done
  # A scratch /tmp and /run, so tools work on a read-only image and leave
  # nothing behind in a writable one.
  for d in tmp run; do
    mount -t tmpfs tmpfs "$IMG_MNT/$d"
    IMG_MOUNTS+=("$IMG_MNT/$d")
  done
}

image_umount() {
  local i
  for ((i = ${#IMG_MOUNTS[@]} - 1; i >= 0; i--)); do
    umount "${IMG_MOUNTS[$i]}" || umount -l "${IMG_MOUNTS[$i]}"
  done
  IMG_MOUNTS=()
  sync
  qemu-nbd --disconnect "$IMG_NBD" >/dev/null
}
