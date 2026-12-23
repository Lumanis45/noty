#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOTFS="${1:-./rootfs}"
OUT_DIR="${2:-./build}"
ESP_SIZE_MB="${ESP_SIZE_MB:-36}"
ROOT_SIZE_MB="${ROOT_SIZE_MB:-512}"

ROOTFS="$(cd "$ROOTFS" && pwd)"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

PATH="/usr/sbin:/sbin:$PATH"

VMLINUZ="${ROOTFS}/boot/vmlinuz"
if [[ ! -e "$VMLINUZ" ]]; then
    echo "Error: kernel not found at $VMLINUZ."
    exit 1
fi

KVER="$(basename "$(ls -d "${ROOTFS}/usr/lib/modules/"* | head -n 1)")"
MOD_DIR="${ROOTFS}/usr/lib/modules/${KVER}"

echo ">>> Building NotyLinux Live system (kernel: ${KVER})"

if command -v depmod >/dev/null 2>&1; then
    depmod -b "$ROOTFS" "$KVER"
fi

# Generate desktop/GTK/font caches and normalize permissions reproducibly
echo ">>> Generating system caches (glib schemas, fontconfig, gdk-pixbuf)..."
if command -v glib-compile-schemas >/dev/null 2>&1 && [[ -d "${ROOTFS}/usr/share/glib-2.0/schemas" ]]; then
    glib-compile-schemas "${ROOTFS}/usr/share/glib-2.0/schemas" 2>/dev/null || true
fi
if command -v unshare >/dev/null 2>&1; then
    unshare -r -R "$ROOTFS" /usr/bin/bash -c '
        export PATH=/usr/bin:/usr/sbin
        [ -x /usr/bin/fc-cache ] && fc-cache -f 2>/dev/null || true
        for q in /usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/gdk-pixbuf-query-loaders /usr/bin/gdk-pixbuf-query-loaders; do
            if [ -x "$q" ]; then "$q" --update-cache 2>/dev/null || true; break; fi
        done
    ' 2>/dev/null || true
fi
[[ -f "${ROOTFS}/usr/bin/sudo" ]] && chmod 4755 "${ROOTFS}/usr/bin/sudo" 2>/dev/null || true
[[ -f "${ROOTFS}/etc/sudoers" ]] && chmod 0440 "${ROOTFS}/etc/sudoers" 2>/dev/null || true
[[ -f "${ROOTFS}/etc/sudoers.d/wheel" ]] && chmod 0440 "${ROOTFS}/etc/sudoers.d/wheel" 2>/dev/null || true
[[ -f "${ROOTFS}/etc/shadow" ]] && chmod 600 "${ROOTFS}/etc/shadow" 2>/dev/null || true
[[ -f "${ROOTFS}/usr/bin/firefox-esr" && ! -e "${ROOTFS}/usr/bin/firefox" ]] && ln -sf firefox-esr "${ROOTFS}/usr/bin/firefox"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 1. Build Live initramfs (supports both live=iso with squashfs and live=usb with ro ext4 + RAM overlayfs)
INITRD="${WORK}/initrd"
mkdir -p "$INITRD"/{bin,dev,proc,sys,live,lower,overlay,newroot,modules}
cp -a "${ROOTFS}/usr/bin/busybox" "$INITRD/bin/busybox"
for cmd in sh mount umount mkdir switch_root insmod sleep ls echo cat; do
    ln -sf busybox "$INITRD/bin/$cmd"
done

for mod in \
    kernel/crypto/crct10dif_common.ko \
    kernel/lib/crc-t10dif.ko \
    kernel/lib/crc64.ko \
    kernel/lib/crc64-rocksoft.ko \
    kernel/block/t10-pi.ko \
    kernel/drivers/scsi/scsi_common.ko \
    kernel/drivers/scsi/scsi_mod.ko \
    kernel/drivers/ata/libata.ko \
    kernel/drivers/ata/ata_piix.ko \
    kernel/drivers/ata/ata_generic.ko \
    kernel/drivers/ata/libahci.ko \
    kernel/drivers/ata/ahci.ko \
    kernel/drivers/usb/common/usb-common.ko \
    kernel/drivers/usb/core/usbcore.ko \
    kernel/drivers/usb/host/ehci-hcd.ko \
    kernel/drivers/usb/host/ehci-pci.ko \
    kernel/drivers/usb/host/xhci-hcd.ko \
    kernel/drivers/usb/host/xhci-pci.ko \
    kernel/drivers/usb/storage/usb-storage.ko \
    kernel/drivers/usb/storage/uas.ko \
    kernel/drivers/nvme/host/nvme-core.ko \
    kernel/drivers/nvme/host/nvme.ko \
    kernel/drivers/scsi/sd_mod.ko \
    kernel/drivers/cdrom/cdrom.ko \
    kernel/drivers/scsi/sr_mod.ko \
    kernel/drivers/virtio/virtio.ko \
    kernel/drivers/virtio/virtio_ring.ko \
    kernel/drivers/virtio/virtio_pci_legacy_dev.ko \
    kernel/drivers/virtio/virtio_pci_modern_dev.ko \
    kernel/drivers/virtio/virtio_pci.ko \
    kernel/drivers/block/virtio_blk.ko \
    kernel/drivers/scsi/virtio_scsi.ko \
    kernel/drivers/block/loop.ko \
    kernel/lib/crc16.ko \
    kernel/crypto/crc32c_generic.ko \
    kernel/fs/mbcache.ko \
    kernel/fs/jbd2/jbd2.ko \
    kernel/fs/ext4/ext4.ko \
    kernel/fs/isofs/isofs.ko \
    kernel/fs/squashfs/squashfs.ko \
    kernel/fs/overlayfs/overlay.ko; do
    [[ -f "${MOD_DIR}/${mod}" ]] && cp -a "${MOD_DIR}/${mod}" "$INITRD/modules/"
done

cat > "$INITRD/init" <<'EOF'
#!/bin/sh
export PATH=/bin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

for mod in \
    crct10dif_common.ko crc-t10dif.ko crc64.ko crc64-rocksoft.ko t10-pi.ko \
    scsi_common.ko scsi_mod.ko libata.ko ata_piix.ko ata_generic.ko libahci.ko ahci.ko \
    usb-common.ko usbcore.ko ehci-hcd.ko ehci-pci.ko xhci-hcd.ko xhci-pci.ko usb-storage.ko uas.ko \
    nvme-core.ko nvme.ko sd_mod.ko cdrom.ko sr_mod.ko \
    virtio.ko virtio_ring.ko virtio_pci_legacy_dev.ko virtio_pci_modern_dev.ko virtio_pci.ko \
    virtio_blk.ko virtio_scsi.ko loop.ko crc16.ko crc32c_generic.ko mbcache.ko jbd2.ko ext4.ko isofs.ko squashfs.ko overlay.ko; do
    [ -f "/modules/$mod" ] && insmod "/modules/$mod" 2>/dev/null || true
done

LIVE_MODE="iso"
LIVE_DEV="/dev/sr0"
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        live=*) LIVE_MODE="${arg#live=}" ;;
        root=*) LIVE_DEV="${arg#root=}" ;;
    esac
done

i=0
while [ ! -b "$LIVE_DEV" ] && [ "$i" -lt 40 ]; do
    sleep 0.1
    i=$((i + 1))
done

# Fallback scan for ISO or installed disk
if [ "$LIVE_MODE" = "disk" ]; then
    if [ ! -b "$LIVE_DEV" ]; then
        for cand in /dev/vda2 /dev/sda2 /dev/nvme0n1p2; do
            if [ -b "$cand" ]; then
                LIVE_DEV="$cand"
                break
            fi
        done
    fi
elif [ ! -b "$LIVE_DEV" ] && [ "$LIVE_MODE" = "iso" ]; then
    for cand in /dev/sr0 /dev/vda /dev/sda; do
        if [ -b "$cand" ]; then
            LIVE_DEV="$cand"
            break
        fi
    done
fi

if [ ! -b "$LIVE_DEV" ]; then
    echo "ERROR: Root device $LIVE_DEV not found! Dropping to initramfs shell."
    exec /bin/sh
fi

if [ "$LIVE_MODE" = "disk" ]; then
    mount -t ext4 -o rw "$LIVE_DEV" /newroot || exec /bin/sh
    umount /proc /sys /dev 2>/dev/null || true
    exec switch_root /newroot /usr/bin/init
fi

if [ "$LIVE_MODE" = "iso" ]; then
    FOUND_ISO=0
    for cand in "$LIVE_DEV" /dev/sr0 /dev/sda /dev/sda1 /dev/sdb /dev/sdb1 /dev/sdc /dev/sdc1 /dev/vda /dev/vda1; do
        [ -b "$cand" ] || continue
        if mount -t iso9660 -o ro "$cand" /live 2>/dev/null; then
            if [ -f /live/live/rootfs.squashfs ]; then
                FOUND_ISO=1
                break
            fi
            umount /live 2>/dev/null || true
        fi
    done
    if [ "$FOUND_ISO" != "1" ]; then
        echo "ERROR: Could not find Live ISO containing /live/live/rootfs.squashfs!"
        exec /bin/sh
    fi
    mount -t squashfs -o ro,loop /live/live/rootfs.squashfs /lower || exec /bin/sh
else
    mount -t ext4 -o ro "$LIVE_DEV" /lower || exec /bin/sh
fi

# Writable RAM layer on top of read-only rootfs (true Live OS behavior)
mount -t tmpfs tmpfs /overlay
mkdir -p /overlay/upper /overlay/work
mount -t overlay overlay -o lowerdir=/lower,upperdir=/overlay/upper,workdir=/overlay/work /newroot || {
    echo "ERROR: overlayfs mount failed!"
    exec /bin/sh
}

umount /proc /sys /dev 2>/dev/null || true
exec switch_root /newroot /usr/bin/init
EOF
chmod 755 "$INITRD/init"

echo ">>> Packing Live & Disk initramfs..."
(
    cd "$INITRD"
    find . | cpio -H newc -o --quiet | gzip -9 > "${WORK}/live-initramfs.cpio.gz"
)

# Embed TUI installer + standalone UEFI disk bootloader into rootfs for 'noty-install'
mkdir -p "${ROOTFS}/usr/share/noty"
if [[ -f "${SCRIPT_DIR}/noty-install.sh" ]]; then
    install -Dm 755 "${SCRIPT_DIR}/noty-install.sh" "${ROOTFS}/usr/bin/noty-install"
fi
cp -f "${WORK}/live-initramfs.cpio.gz" "${ROOTFS}/usr/share/noty/disk-initramfs.cpio.gz"
if command -v grub-mkstandalone >/dev/null 2>&1 && [[ -d /usr/lib/grub/x86_64-efi ]]; then
    cat > "${WORK}/disk-grub.cfg" <<'EOF'
set timeout=2
set default=0
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console

menuentry "NotyLinux" {
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root notylinux
    linux /boot/vmlinuz live=disk root=auto rw console=ttyS0,115200 console=tty0
    initrd /boot/initramfs.cpio.gz
}
EOF
    grub-mkstandalone \
        --format=x86_64-efi \
        --output="${ROOTFS}/usr/share/noty/BOOTX64.EFI" \
        --locales="" \
        --fonts="" \
        "boot/grub/grub.cfg=${WORK}/disk-grub.cfg"
fi

# 2. If mksquashfs + xorriso are available, build a true hybrid UEFI Live ISO (zero mtools needed!)
if command -v mksquashfs >/dev/null 2>&1 && command -v xorriso >/dev/null 2>&1; then
    ISO_DIR="${WORK}/iso"
    mkdir -p "${ISO_DIR}/boot" "${ISO_DIR}/live"

    echo ">>> Compressing rootfs into SquashFS (zstd, -all-root, excluding /usr/pkg/cache)..."
    mksquashfs "$ROOTFS" "${ISO_DIR}/live/rootfs.squashfs" -comp zstd -all-root -noappend -no-progress -e usr/pkg/cache
    cp -L "$VMLINUZ" "${ISO_DIR}/boot/vmlinuz"
    cp -f "${WORK}/live-initramfs.cpio.gz" "${ISO_DIR}/boot/initramfs.cpio.gz"

    echo ">>> Building standalone UEFI GRUB image for ISO..."
    cat > "${WORK}/iso-grub.cfg" <<'EOF'
set timeout=2
set default=0
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console

menuentry "NotyLinux LiveISO" {
    insmod iso9660
    insmod part_gpt
    search --no-floppy --label --set=root NOTYLIVE
    linux /boot/vmlinuz live=iso root=/dev/sr0 console=ttyS0,115200 console=tty0
    initrd /boot/initramfs.cpio.gz
}
EOF

    grub-mkstandalone \
        --format=x86_64-efi \
        --output="${WORK}/BOOTX64.EFI" \
        --locales="" \
        --fonts="" \
        "boot/grub/grub.cfg=${WORK}/iso-grub.cfg"

    python3 "${SCRIPT_DIR}/mkfat32.py" "${WORK}/BOOTX64.EFI" "${WORK}/efi.img" "$ESP_SIZE_MB"

    ISO_OUT="${OUT_DIR}/notylinux-live.iso"
    rm -f "$ISO_OUT"
    echo ">>> Building hybrid UEFI Live ISO (CD-ROM + USB bootable): ${ISO_OUT}..."
    xorriso -as mkisofs \
        -R -J \
        -V "NOTYLIVE" \
        -partition_offset 16 \
        -append_partition 2 0xef "${WORK}/efi.img" \
        -e --interval:appended_partition_2:all:: \
        -no-emul-boot \
        -o "$ISO_OUT" \
        "$ISO_DIR"

    echo ""
    echo ">>> Live ISO ready!"
    ls -lh "$ISO_OUT"
    echo ""
    exit 0
fi

# 3. Fallback: build UEFI Live USB GPT image (ro ext4 + RAM overlayfs)
echo ">>> Note: 'mksquashfs' and 'xorriso' not found — building UEFI Live USB image (ro ext4 + RAM overlayfs)."
cp -f "${WORK}/live-initramfs.cpio.gz" "${ROOTFS}/boot/live-initramfs.cpio.gz"

ROOT_IMG="${WORK}/live-root.ext4"
mkfs.ext4 -q -F -L notylive -d "$ROOTFS" "$ROOT_IMG" "${ROOT_SIZE_MB}M"

cat > "${WORK}/grub.cfg" <<'EOF'
set timeout=1
set default=0
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console

menuentry "NotyLinux Live" {
    insmod part_gpt
    insmod ext2
    search --no-floppy --label --set=root notylive
    linux /boot/vmlinuz live=usb root=/dev/vda2 console=ttyS0,115200 console=tty0
    initrd /boot/live-initramfs.cpio.gz
}
EOF

grub-mkstandalone \
    --format=x86_64-efi \
    --output="${WORK}/BOOTX64.EFI" \
    --locales="" \
    --fonts="" \
    "boot/grub/grub.cfg=${WORK}/grub.cfg"

python3 "${SCRIPT_DIR}/mkfat32.py" "${WORK}/BOOTX64.EFI" "${WORK}/esp.img" "$ESP_SIZE_MB"

LIVE_IMG="${OUT_DIR}/notylinux-live-usb.img"
total_mb=$((1 + ESP_SIZE_MB + ROOT_SIZE_MB + 1))
rm -f "$LIVE_IMG"
truncate -s "${total_mb}M" "$LIVE_IMG"

sfdisk -q "$LIVE_IMG" <<EOF
label: gpt
start=1M, size=${ESP_SIZE_MB}M, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="NOTY-ESP"
start=$((1 + ESP_SIZE_MB))M, size=${ROOT_SIZE_MB}M, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="notylive"
EOF

dd if="${WORK}/esp.img" of="$LIVE_IMG" bs=1M seek=1 conv=notrunc status=none
dd if="$ROOT_IMG" of="$LIVE_IMG" bs=1M seek=$((1 + ESP_SIZE_MB)) conv=notrunc status=none

echo ""
echo ">>> Live UEFI USB image ready!"
ls -lh "$LIVE_IMG"
