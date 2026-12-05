#!/usr/bin/env bash
set -euo pipefail

DEFAULT_DEVICE="/dev/sdc"
DEFAULT_FS="vfat"
DEFAULT_LABEL="MY_USB"
DEVICE="" FS_TYPE="" LABEL=""

die() { echo "Error: $*" >&2; exit 1; }

usage() {
  cat <<USAGE
Usage: ${0##*/} [-d DEVICE] [-t FS_TYPE] [-l LABEL] [-h]
  -d DEVICE   Whole USB disk       (default: $DEFAULT_DEVICE)
  -t FS_TYPE  vfat | exfat | ext4  (default: $DEFAULT_FS)
  -l LABEL    Volume label         (default: $DEFAULT_LABEL)
  -h          Show this help
Missing values are prompted for. Nothing is erased until you type YES.
USAGE
}

# prompt VARNAME QUESTION DEFAULT  (skipped if already set by an option)
prompt() {
  local -n ref=$1
  if [ -z "$ref" ]; then
    read -r -p "$2 [$3]: " ref
    ref=${ref:-$3}
  fi
}

# ---- 1. Collect parameters ----
while getopts ":d:t:l:h" opt; do
  case $opt in
    d) DEVICE=$OPTARG ;;
    t) FS_TYPE=$OPTARG ;;
    l) LABEL=$OPTARG ;;
    h) usage; exit 0 ;;
    :) die "Option -$OPTARG needs a value." ;;
    *) die "Unknown option -$OPTARG (see -h)." ;;
  esac
done
shift $((OPTIND - 1))
[ $# -eq 0 ] || die "Unexpected argument: $1 (see -h)."
[ -t 0 ] || die "Run this from an interactive terminal."

echo "Available disks:"
lsblk -dpo NAME,SIZE,TRAN,MODEL
echo
prompt DEVICE  "Device" "$DEFAULT_DEVICE"
prompt FS_TYPE "Filesystem (vfat/exfat/ext4)" "$DEFAULT_FS"
prompt LABEL   "Label" "$DEFAULT_LABEL"

# ---- 2. Validate everything BEFORE touching the disk ----
[ -b "$DEVICE" ] || die "Block device $DEVICE not found."
DEVICE=$(readlink -f "$DEVICE")
[ "$(lsblk -dno TYPE "$DEVICE")" = "disk" ] || die "$DEVICE is not a whole disk."

tran=$(lsblk -dno TRAN "$DEVICE" | tr -d ' ')
[ "$tran" = "usb" ] || die "$DEVICE is not a USB disk (transport: ${tran:-unknown})."

mounts=$(lsblk -nro MOUNTPOINT "$DEVICE")
if grep -Eqx '/|/home|/usr|/var|/boot|/boot/efi|\[SWAP\]' <<<"$mounts"; then
  die "$DEVICE holds a system mount or swap. Refusing."
fi

FS_TYPE=${FS_TYPE,,}
case $FS_TYPE in
  vfat|fat32) FS_TYPE=vfat; PKG=dosfstools; MAX=11; HINT=fat32 ;;
  exfat)      PKG=exfatprogs; MAX=11; HINT=fat32 ;;
  ext4)       PKG=e2fsprogs;  MAX=16; HINT=ext4 ;;
  *) die "Unsupported filesystem '$FS_TYPE'. Use vfat, exfat or ext4." ;;
esac

label_re='^[A-Za-z0-9_ -]+$'
[[ $LABEL =~ $label_re ]] || die "Label may contain only letters, digits, space, _ and -."
(( ${#LABEL} <= MAX )) || die "Label too long for $FS_TYPE (max $MAX characters)."
if [ "$FS_TYPE" = vfat ]; then LABEL=${LABEL^^}; fi

for cmd in wipefs parted udevadm; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd not found."
done
command -v "mkfs.$FS_TYPE" >/dev/null 2>&1 ||
  die "mkfs.$FS_TYPE not found. Install it with: sudo dnf install $PKG"

# ---- 3. Confirm ----
echo
echo "Device     : $DEVICE"
echo "Filesystem : $FS_TYPE"
echo "Label      : $LABEL"
echo
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT,MODEL "$DEVICE"
echo
read -r -p "ALL DATA on $DEVICE will be PERMANENTLY ERASED. Type YES to continue: " confirm
[ "$confirm" = "YES" ] || { echo "Aborted. Nothing was changed."; exit 1; }

# ---- 4. Format ----
echo "Unmounting..."
mapfile -t mounted < <(lsblk -nlo MOUNTPOINT "$DEVICE")
for mp in "${mounted[@]}"; do
  [ -z "$mp" ] || sudo umount "$mp"
done

echo "Creating a new GPT partition table..."
sudo wipefs -a "$DEVICE"
sudo parted -s "$DEVICE" mklabel gpt
sudo parted -s -a optimal "$DEVICE" mkpart primary "$HINT" 0% 100%
[ "$FS_TYPE" = ext4 ] || sudo parted -s "$DEVICE" set 1 msftdata on
sudo udevadm settle

PART=$(lsblk -nlpo NAME,TYPE "$DEVICE" | awk '$2 == "part" {print $1}')
[ -b "$PART" ] || die "New partition not found on $DEVICE."
sudo wipefs -a "$PART"

echo "Formatting $PART as $FS_TYPE..."
case $FS_TYPE in
  vfat)  sudo mkfs.vfat -F 32 -n "$LABEL" "$PART" ;;
  exfat) sudo mkfs.exfat -L "$LABEL" "$PART" ;;
  ext4)  sudo mkfs.ext4 -L "$LABEL" "$PART" ;;
esac

sync
sudo udevadm settle
lsblk -o NAME,FSTYPE,LABEL,SIZE "$PART"

if udisksctl power-off -b "$DEVICE"; then
  echo "Done. Safe to unplug $DEVICE."
else
  echo "Formatted, but power-off failed. Eject $DEVICE manually before unplugging."
fi
