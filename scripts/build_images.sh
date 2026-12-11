#!/usr/bin/env bash
# build_images.sh — build Ubuntu images for NMS-SM-RK3568 (single rootfs).
#
#   sudo ./scripts/build_images.sh
#
# Output:
#   output/ubuntu-emmc.img   p1 boot + p2 rootfs + p3 data (disk id 0x35680001)
#   output/ubuntu-sd.img     the same for an SD card (disk id 0x35680002)
#
# The layout comes from scripts/layout.env (SLOTS=1: no A/B, one rootfs). The
# disk is assembled by scripts/mkdisk.py — the same tool the Buildroot tree uses,
# so both schemes keep the same geometry and boot.scr format.

set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REF="$ROOT/reference"
UBUNTU_DIR="$ROOT/inputs/ubuntu"
BASE_XZ="$UBUNTU_DIR/ubuntu-26.04.1-preinstalled-server-arm64.img.xz"
BASE_IMG="$ROOT/work/ubuntu-base.img"
OUT="$ROOT/output"
TMP="$ROOT/work/image-build"
SCRIPTS="$ROOT/scripts"

LAYOUT="${LAYOUT_ENV:-$SCRIPTS/layout.env}"
# shellcheck source=layout.env
. "$LAYOUT"

KVER="${KERNEL_VERSION:-6.12.61}"
DTB="rk3568-inmys-smarc-evm.dtb"
IMAGE_VERSION="${IMAGE_VERSION:-$(git -C "$ROOT" describe --tags --always --dirty 2>/dev/null || echo dev)}"

ROOTFS_IMG="$TMP/rootfs.ext4"
BASE_LOOP=""
ACTIVE_LOOP=""
BASE_MNT="$TMP/base"
ROOT_MNT="$TMP/root"

fail() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"; }
cleanup() {
    set +e
    mountpoint -q "$ROOT_MNT" && umount "$ROOT_MNT"
    [[ -n "$ACTIVE_LOOP" ]] && losetup -d "$ACTIVE_LOOP"
    mountpoint -q "$BASE_MNT" && umount "$BASE_MNT"
    [[ -n "$BASE_LOOP" ]] && losetup -d "$BASE_LOOP"
}
trap cleanup EXIT

[[ $EUID -eq 0 ]] || fail "Run with sudo: sudo $0"
for tool in xz sha256sum losetup lsblk mount umount mountpoint rsync mkfs.ext4 \
            dd openssl truncate python3 debugfs tune2fs; do
    need "$tool"
done

[[ -f "$BASE_XZ" ]] || fail "Ubuntu image missing. Run ./scripts/download_ubuntu.sh first"
[[ -f "$UBUNTU_DIR/SHA256SUMS" ]] || fail "Official SHA256SUMS missing. Run ./scripts/download_ubuntu.sh first"
[[ -d "$REF/modules/$KVER" ]] || fail "Reference kernel modules missing; install the reference bundle"
[[ -f "$REF/kernel/Image" ]] || fail "Missing reference kernel Image"
[[ -f "$REF/kernel/$DTB" ]] || fail "Missing reference DTB"
[[ -f "$SCRIPTS/mkdisk.py" ]] || fail "Missing $SCRIPTS/mkdisk.py"
UBOOT_BIN="${UBOOT_BIN:-$REF/boot/u-boot-rockchip.bin}"
[[ -f "$UBOOT_BIN" ]] || fail "Missing U-Boot: $UBOOT_BIN (set UBOOT_BIN=...)"

EXPECTED_SHA256="$(awk -v file="$(basename "$BASE_XZ")" '$2 == "*" file || $2 == file { print $1 }' "$UBUNTU_DIR/SHA256SUMS")"
[[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || fail "Ubuntu image entry not found in SHA256SUMS"
printf '%s  %s\n' "$EXPECTED_SHA256" "$BASE_XZ" | sha256sum --check

mkdir -p "$OUT" "$TMP" "$BASE_MNT" "$ROOT_MNT"
rm -f "$OUT/ubuntu-emmc.img" "$OUT/ubuntu-sd.img" "$OUT/SHA256SUMS"

if [[ ! -s "$BASE_IMG" || "$BASE_XZ" -nt "$BASE_IMG" ]]; then
    echo "[1/5] Decompressing Ubuntu base image..."
    xz -t "$BASE_XZ"
    xz -T0 -dc "$BASE_XZ" > "$BASE_IMG.part"
    mv "$BASE_IMG.part" "$BASE_IMG"
else
    echo "[1/5] Using cached decompressed Ubuntu base image."
fi

echo "[2/5] Mounting Ubuntu root filesystem..."
BASE_LOOP="$(losetup --find --show --partscan "$BASE_IMG")"
command -v udevadm >/dev/null && udevadm settle || true
BASE_PART=""
while read -r name fstype; do
    if [[ "$fstype" == "ext4" ]]; then BASE_PART="$name"; break; fi
done < <(lsblk -nrpo NAME,FSTYPE "$BASE_LOOP")
[[ -n "$BASE_PART" ]] || fail "No ext4 partition found in the Ubuntu base image"
mount -o ro,noload "$BASE_PART" "$BASE_MNT"

read -rsp "Password for Ubuntu user 'user': " PW1; echo
read -rsp "Repeat password: " PW2; echo
[[ -n "$PW1" ]] || fail "Empty password"
[[ "$PW1" == "$PW2" ]] || fail "Passwords do not match"
PASS_HASH="$(printf '%s' "$PW1" | openssl passwd -6 -stdin)"
unset PW1 PW2

echo "[3/5] Building root filesystem (${SLOT_MIB} MiB)..."
rm -f "$ROOTFS_IMG"
truncate -s "${SLOT_MIB}M" "$ROOTFS_IMG"
mkfs.ext4 -q -F -m 0 -L rootfs_template "$ROOTFS_IMG"
ACTIVE_LOOP="$(losetup --find --show "$ROOTFS_IMG")"
mount "$ACTIVE_LOOP" "$ROOT_MNT"
rsync -aHAXx --numeric-ids "$BASE_MNT/" "$ROOT_MNT/"

# Kernel, DTB and modules from the verified Buildroot build
mkdir -p "$ROOT_MNT/boot"
find "$ROOT_MNT/boot" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
install -D -m 0644 "$REF/kernel/Image" "$ROOT_MNT/boot/Image"
install -D -m 0644 "$REF/kernel/$DTB" "$ROOT_MNT/boot/$DTB"
mkdir -p "$ROOT_MNT/lib/modules/$KVER"
rsync -aHAX "$REF/modules/$KVER/" "$ROOT_MNT/lib/modules/$KVER/"
if [[ -d "$REF/firmware" ]]; then
    mkdir -p "$ROOT_MNT/lib/firmware"
    rsync -a "$REF/firmware/" "$ROOT_MNT/lib/firmware/"
fi

# Booting is done by /boot.scr from p1 (see scripts/boot.cmd.in).
# extlinux.conf is deliberately not created: otherwise the bootmeth order would
# decide whether the A/B logic runs at all.

# fstab: boot FAT32 (p1) and data (p3) by PARTUUID of the same medium
cat > "$ROOT_MNT/etc/fstab" <<FSTAB
# __BOOT_PARTUUID__ / __DATA_PARTUUID__ are substituted by mkdisk.py:
#   p1 — <disk-id>-01, p3 — <disk-id>-03
PARTUUID=__BOOT_PARTUUID__ /boot/firmware vfat umask=0077,nofail,x-systemd.device-timeout=10 0 2
PARTUUID=__DATA_PARTUUID__ /opt ext4 defaults,noatime,nofail,x-systemd.device-timeout=10 0 2
FSTAB
mkdir -p "$ROOT_MNT/opt" "$ROOT_MNT/boot/firmware"

# No A/B on Ubuntu: there is only one rootfs, so nothing to confirm.

cat > "$ROOT_MNT/etc/nms-image-release" <<RELEASE
PRODUCT=NMS-SM-RK3568
IMAGE_VERSION=$IMAGE_VERSION
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
KERNEL_VERSION=$KVER
DTB=$DTB
LAYOUT=slots=$SLOTS,slot_mib=$SLOT_MIB,store_mib=$STORE_MIB
RELEASE

echo "nms-sm-rk3568" > "$ROOT_MNT/etc/hostname"
cat > "$ROOT_MNT/etc/hosts" <<'HOSTS'
127.0.0.1 localhost
127.0.1.1 nms-sm-rk3568
::1 localhost ip6-localhost ip6-loopback
HOSTS

mkdir -p "$ROOT_MNT/etc/netplan"
find "$ROOT_MNT/etc/netplan" -type f -name '*.yaml' -delete
cat > "$ROOT_MNT/etc/netplan/99-rk3568.yaml" <<'NETPLAN'
network:
  version: 2
  renderer: networkd
  ethernets:
    wired:
      match:
        name: "e*"
      dhcp4: true
NETPLAN

rm -rf "$ROOT_MNT/var/lib/cloud"
mkdir -p "$ROOT_MNT/var/lib/cloud/seed/nocloud" "$ROOT_MNT/etc/cloud/cloud.cfg.d"
cat > "$ROOT_MNT/etc/cloud/cloud.cfg.d/99-rk3568.cfg" <<'CLOUDCFG'
datasource_list: [ NoCloud ]
CLOUDCFG
cat > "$ROOT_MNT/var/lib/cloud/seed/nocloud/meta-data" <<META
instance-id: rk3568-ubuntu
local-hostname: nms-sm-rk3568
META
cat > "$ROOT_MNT/var/lib/cloud/seed/nocloud/user-data" <<USERDATA
#cloud-config
hostname: nms-sm-rk3568
manage_etc_hosts: true
ssh_pwauth: true
users:
  - default
  - name: user
    gecos: RK3568 User
    groups: [adm, sudo]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    passwd: '$PASS_HASH'
USERDATA
: > "$ROOT_MNT/etc/machine-id"

for unit in systemd-networkd.service ssh.service; do
    if [[ -f "$ROOT_MNT/usr/lib/systemd/system/$unit" || -f "$ROOT_MNT/lib/systemd/system/$unit" ]]; then
        systemctl --root="$ROOT_MNT" enable "$unit" >/dev/null 2>&1 || true
    fi
done

umount "$ROOT_MNT"
losetup -d "$ACTIVE_LOOP"
ACTIVE_LOOP=""

echo "[4/5] Assembling disk images (p1 boot + p2 rootfs + p3 data)..."
for medium in emmc sd; do
    python3 "$SCRIPTS/mkdisk.py" build \
        --medium "$medium" \
        --rootfs "$ROOTFS_IMG" \
        --uboot "$UBOOT_BIN" \
        --out "$OUT/ubuntu-$medium.img" \
        --layout "$LAYOUT"
done

echo "[5/5] Done"
ls -lh "$OUT/ubuntu-emmc.img" "$OUT/ubuntu-sd.img"
echo
echo "eMMC: sudo ./scripts/flash_emmc.sh"
echo "SD:   sudo ./scripts/flash_sd.sh --list   # then: sudo ./scripts/flash_sd.sh /dev/sdX"
