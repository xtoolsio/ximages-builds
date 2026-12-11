# shellcheck shell=bash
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
IMG_NBD_PIDFILE=""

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
  IMG_NBD_PIDFILE="$(mktemp)"
  qemu-nbd $ro_flag --pid-file="$IMG_NBD_PIDFILE" --connect="$IMG_NBD" "$qcow2"
  # sysfs, not /dev, says when the kernel has read the partition table:
  # nodes left in /dev by an earlier attach can exist before that.
  local dev
  dev="$(basename "$IMG_NBD")"
  for _ in $(seq 1 40); do
    partprobe "$IMG_NBD" 2>/dev/null || true
    ls /sys/block/"$dev"/"$dev"p* >/dev/null 2>&1 && break
    sleep 0.5
  done
  _image_partition_nodes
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

# Unmount everything, innermost first, then detach. Never a lazy unmount: a
# filesystem detached before it is written back is shipped with a journal
# still to replay. If something holds a mount, say what and fail.
image_umount() {
  local i m rc=0
  sync
  for ((i = ${#IMG_MOUNTS[@]} - 1; i >= 0; i--)); do
    m="${IMG_MOUNTS[$i]}"
    if ! umount "$m"; then
      echo "image_umount: $m is busy:" >&2
      fuser -vm "$m" >&2 || true
      rc=1
    fi
  done
  IMG_MOUNTS=()
  if [ "$rc" -ne 0 ]; then
    echo "image_umount: left $IMG_NBD attached so nothing is lost" >&2
    return 1
  fi
  sync
  blockdev --flushbufs "$IMG_NBD"
  qemu-nbd --disconnect "$IMG_NBD" >/dev/null
  # The qemu-nbd server writes the last blocks into the qcow2 after the
  # client detaches. Wait for it to exit, or the image can be read (or the
  # job end) before the final writes land: ext4 then reads "needs_recovery".
  local pid
  pid="$(cat "$IMG_NBD_PIDFILE" 2>/dev/null || true)"
  if [ -n "$pid" ]; then
    for _ in $(seq 1 120); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null; then
      echo "image_umount: qemu-nbd ($pid) has not exited after detach" >&2
      return 1
    fi
  fi
  rm -f "$IMG_NBD_PIDFILE"
}
