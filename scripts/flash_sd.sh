#!/usr/bin/env bash
# flash_sd.sh — write output/ubuntu-sd.img to an SD card or a USB stick.
#
#   sudo ./scripts/flash_sd.sh --list      # show removable devices
#   sudo ./scripts/flash_sd.sh /dev/sdb    # flash, asks to confirm
#   sudo ./scripts/flash_sd.sh /dev/sdb -y # flash without confirmation
#
# Unlike flash_emmc.sh this needs no Maskrom and no xrock: the card is a plain
# block device on the host. The board boots from the card when it is inserted,
# because U-Boot scans mmc1 (SD) before mmc0 (eMMC). A USB stick can be written
# the same way, but boot.scr loads the system from an mmc device only, so
# booting from USB is not supported yet.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="$ROOT/output/ubuntu-sd.img"

# u-boot-rockchip.bin starts at sector 64 and begins with the "RKNS" magic.
UBOOT_SECTOR=64
UBOOT_MAGIC="RKNS"

# Partition node names differ by device type: /dev/sdb1, but /dev/mmcblk0p1 and
# /dev/nvme0n1p1 get a "p" before the number.
part_node() {
    case "$1" in
        *[0-9]) printf '%sp%s' "$1" "$2" ;;
        *)      printf '%s%s' "$1" "$2" ;;
    esac
}

# List the partition nodes of a disk that currently exist.
part_nodes() {
    local n node
    for n in 1 2 3 4; do
        node="$(part_node "$1" "$n")"
        [ -e "$node" ] && printf '%s\n' "$node"
    done
}

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[*] $*"; }
ok() { echo "[+] $*"; }

usage() {
    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

list_devices() {
    echo "Removable devices:"
    lsblk -dno NAME,RM,SIZE,TRAN,MODEL | awk '$2 == 1'
    echo
    echo "Check the model and size, then run: sudo $0 /dev/sdX"
}

DEV=""
ASSUME_YES=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --list|-l) list_devices; exit 0 ;;
        -y|--yes) ASSUME_YES=1 ;;
        -h|--help) usage 0 ;;
        -*) die "unknown option: $1" ;;
        *) DEV="$1" ;;
    esac
    shift
done

[[ -n "$DEV" ]] || usage 1
[[ $EUID -eq 0 ]] || die "run with sudo: sudo $0 $DEV"
[[ -b "$DEV" ]] || die "$DEV is not a block device"

DEV="$(readlink -f "$DEV")"
[[ -f "$IMAGE" ]] || die "$IMAGE not found. Run ./scripts/build_images.sh first."

# Refuse to touch the disk that holds the host root filesystem.
root_src="$(findmnt -no SOURCE / 2>/dev/null || true)"
case "$root_src" in
    "$DEV"|"$DEV"*) die "$DEV holds the host root filesystem" ;;
esac

image_size="$(stat -c%s "$IMAGE")"
device_size="$(blockdev --getsize64 "$DEV")"
[[ "$device_size" -ge "$image_size" ]] ||
    die "medium ($((device_size / 1048576)) MiB) is smaller than the image ($((image_size / 1048576)) MiB)"

lsblk "$DEV"
echo

if [[ $ASSUME_YES -eq 0 ]]; then
    read -r -p "This will destroy all data on $DEV. Type the device path to continue: " answer
    [[ "$answer" == "$DEV" ]] || die "cancelled"
fi

# A mounted partition would be written to behind the kernel's back, so a busy
# device is a hard error rather than a warning.
PARTS=()
while IFS= read -r node; do PARTS+=("$node"); done < <(part_nodes "$DEV")
for part in ${PARTS[@]+"${PARTS[@]}"}; do
    if findmnt -no TARGET "$part" >/dev/null 2>&1; then
        umount "$part" || die "$part is busy: unmount it (or close the file manager) and retry"
    fi
done
sync

info "writing $IMAGE -> $DEV"
dd if="$IMAGE" of="$DEV" bs=4M conv=fsync status=progress
sync

command -v partprobe >/dev/null && partprobe "$DEV" 2>/dev/null || true
command -v udevadm >/dev/null && udevadm settle 2>/dev/null || true

# Read back the two markers that make the card bootable: the MBR signature and
# the U-Boot image at sector 64.
mbr_sig="$(dd if="$DEV" bs=1 skip=510 count=2 status=none | od -An -tx1 | tr -d ' \n')"
[[ "$mbr_sig" == "55aa" ]] || die "MBR signature missing on $DEV — the write did not complete"

uboot_magic="$(dd if="$DEV" bs=512 skip="$UBOOT_SECTOR" count=1 status=none | head -c4)"
[[ "$uboot_magic" == "$UBOOT_MAGIC" ]] || die "U-Boot image not found at sector $UBOOT_SECTOR on $DEV"

PARTS=()
while IFS= read -r node; do PARTS+=("$node"); done < <(part_nodes "$DEV")
((${#PARTS[@]})) && blkid "${PARTS[@]}" || true

ok "SD card is ready"
echo
echo "Insert the card into the board and power it on: U-Boot scans mmc1 (SD) first,"
echo "so the system starts from the card even when eMMC holds another system."
echo "Check after boot: cat /proc/cmdline   # root=PARTUUID=35680002-02"
