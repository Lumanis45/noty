#!/usr/bin/env bash
set -euo pipefail

PATH="/usr/bin:/usr/sbin:/bin:/sbin:$PATH"

AUTO_DISK=""
TARGET_HOST="notylinux"
TARGET_USER="guest"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto) AUTO_DISK="$2"; shift 2 ;;
        --hostname) TARGET_HOST="$2"; shift 2 ;;
        --user) TARGET_USER="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: noty-install [--auto /dev/vda] [--hostname name] [--user name]"
            exit 0
            ;;
        *) echo "Unknown arg: $1"; exit 1 ;;
    esac
done

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Error: noty-install must be run as root (try: sudo noty-install)."
    exit 1
fi

TITLE="NotyLinux Installer v0.1"
PART_MODE="auto"
DISK="$AUTO_DISK"
EFI_PART=""
ROOT_PART=""
HOME_PART=""
HOME_FORMAT="no"
SWAP_PART=""

_list_disks_menu() {
    DISK_MENU=()
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        read -r dname dsize dmodel <<< "$line"
        [[ "$dname" == sr* || "$dname" == loop* || "$dname" == ram* ]] && continue
        DISK_MENU+=("/dev/${dname}" "${dsize}  ${dmodel:-Disk}")
    done <<< "$(lsblk -dn -o NAME,SIZE,MODEL 2>/dev/null || true)"
}

_list_parts_menu() {
    local allow_none="${1:-0}"
    PART_MENU=()
    [[ "$allow_none" == "1" ]] && PART_MENU+=("NONE" "Skip / do not use")
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        read -r pname psize pfstype plabel <<< "$line"
        [[ "$pname" == sr* || "$pname" == loop* || "$pname" == ram* ]] && continue
        PART_MENU+=("/dev/${pname}" "${psize}  ${pfstype:-unformatted}  ${plabel:-}")
    done <<< "$(lsblk -rn -o NAME,SIZE,FSTYPE,LABEL,TYPE 2>/dev/null | awk '$NF == "part" { $NF=""; print }' || true)"
}

if [[ -z "$DISK" ]]; then
    command -v whiptail >/dev/null 2>&1 || { echo "Error: whiptail not found."; exit 1; }

    whiptail --title "$TITLE" --msgbox \
        "Welcome to the NotyLinux UEFI Installer!\n\nChoose automatic whole-disk GPT partitioning or manual partitioning (cfdisk + custom /, /boot/efi, /home, swap)." \
        12 66

    PART_MODE=$(whiptail --title "$TITLE" --menu "Select partitioning mode:" 13 66 2 \
        "auto"   "Automatic (wipe whole disk: 256M EFI + ext4 Root)" \
        "manual" "Manual (run cfdisk & pick /, /boot/efi, /home, swap)" \
        3>&1 1>&2 2>&3) || exit 0

    if [[ "$PART_MODE" == "auto" ]]; then
        _list_disks_menu
        if [[ "${#DISK_MENU[@]}" -eq 0 ]]; then
            whiptail --title "$TITLE" --msgbox "No installable disks found!" 8 44
            exit 1
        fi
        DISK=$(whiptail --title "$TITLE" --menu "Select target disk to wipe & install NotyLinux onto:" 16 66 8 "${DISK_MENU[@]}" 3>&1 1>&2 2>&3) || exit 0
    else
        # Optional cfdisk launch before picking partitions
        if whiptail --title "$TITLE" --yesno "Would you like to open cfdisk to create/edit partitions first?" 9 62; then
            _list_disks_menu
            if [[ "${#DISK_MENU[@]}" -gt 0 ]]; then
                CF_DISK=$(whiptail --title "$TITLE" --menu "Select disk to partition with cfdisk:" 16 66 8 "${DISK_MENU[@]}" 3>&1 1>&2 2>&3) || exit 0
                cfdisk "$CF_DISK"
                partprobe "$CF_DISK" 2>/dev/null || true
                udevadm settle --timeout=5 2>/dev/null || sleep 1
            fi
        fi

        _list_parts_menu 0
        if [[ "${#PART_MENU[@]}" -eq 0 ]]; then
            whiptail --title "$TITLE" --msgbox "No partitions found! Please create partitions first." 9 54
            exit 1
        fi

        EFI_PART=$(whiptail --title "$TITLE" --menu "Select EFI System Partition (/boot/efi, FAT32):" 16 66 8 "${PART_MENU[@]}" 3>&1 1>&2 2>&3) || exit 0
        ROOT_PART=$(whiptail --title "$TITLE" --menu "Select Root Partition (/, will be formatted ext4):" 16 66 8 "${PART_MENU[@]}" 3>&1 1>&2 2>&3) || exit 0

        if [[ "$EFI_PART" == "$ROOT_PART" ]]; then
            whiptail --title "$TITLE" --msgbox "Error: /boot/efi and / cannot be the same partition!" 9 56
            exit 1
        fi

        _list_parts_menu 1
        HOME_PART=$(whiptail --title "$TITLE" --menu "Select optional /home partition (or NONE):" 16 66 8 "${PART_MENU[@]}" 3>&1 1>&2 2>&3) || exit 0
        if [[ "$HOME_PART" != "NONE" ]]; then
            if whiptail --title "$TITLE" --defaultno --yesno "Format ${HOME_PART} as ext4? (Choose No to keep existing data)" 9 64; then
                HOME_FORMAT="yes"
            fi
        else
            HOME_PART=""
        fi

        SWAP_PART=$(whiptail --title "$TITLE" --menu "Select optional swap partition (or NONE):" 16 66 8 "${PART_MENU[@]}" 3>&1 1>&2 2>&3) || exit 0
        [[ "$SWAP_PART" == "NONE" ]] && SWAP_PART=""
    fi

    TARGET_HOST=$(whiptail --title "$TITLE" --inputbox "Enter hostname:" 10 50 "$TARGET_HOST" 3>&1 1>&2 2>&3) || exit 0
    TARGET_USER=$(whiptail --title "$TITLE" --inputbox "Enter primary username:" 10 50 "$TARGET_USER" 3>&1 1>&2 2>&3) || exit 0

    if [[ "$PART_MODE" == "auto" ]]; then
        SUMMARY="WARNING: ALL DATA ON ${DISK} WILL BE ERASED!\n\n  Mode     : Automatic GPT (256M EFI + ext4 /)\n  Disk     : ${DISK}\n  Hostname : ${TARGET_HOST}\n  User     : ${TARGET_USER}"
    else
        SUMMARY="Review installation plan:\n\n  Mode     : Manual\n  /boot/efi: ${EFI_PART}\n  / (root) : ${ROOT_PART} (format ext4)\n  /home    : ${HOME_PART:-none} (format: ${HOME_FORMAT})\n  swap     : ${SWAP_PART:-none}\n  Hostname : ${TARGET_HOST}\n  User     : ${TARGET_USER}"
    fi
    whiptail --title "$TITLE" --yesno "${SUMMARY}\n\nProceed with installation?" 16 66 || exit 0
fi

# Partitioning & formatting
if [[ "$PART_MODE" == "auto" ]]; then
    if [[ ! -b "$DISK" ]]; then
        echo "Error: '$DISK' is not a valid block device."
        exit 1
    fi
    if [[ "$DISK" == *nvme* || "$DISK" == *mmcblk* || "$DISK" == *loop* ]]; then
        EFI_PART="${DISK}p1"
        ROOT_PART="${DISK}p2"
    else
        EFI_PART="${DISK}1"
        ROOT_PART="${DISK}2"
    fi

    echo ">>> [1/6] Partitioning ${DISK} (GPT: 256M EFI + ext4 Root)..."
    umount "${EFI_PART}" "${ROOT_PART}" /mnt/boot/efi /mnt/home /mnt 2>/dev/null || true
    sfdisk -q --wipe always "$DISK" <<EOF
label: gpt
size=256M, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="NOTY-ESP"
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="notylinux"
EOF
    partprobe "$DISK" 2>/dev/null || true
    udevadm settle --timeout=5 2>/dev/null || sleep 1
    for _ in $(seq 1 20); do
        [[ -b "$EFI_PART" && -b "$ROOT_PART" ]] && break
        sleep 0.2
    done

    echo ">>> [2/6] Formatting ${EFI_PART} (FAT32) and ${ROOT_PART} (ext4)..."
    mkfs.fat -F 32 -n NOTY-ESP "$EFI_PART" >/dev/null
    mkfs.ext4 -q -F -L notylinux "$ROOT_PART"
else
    echo ">>> [1/6] Using manual partition layout..."
    umount "${EFI_PART}" "${ROOT_PART}" /mnt/boot/efi /mnt/home /mnt 2>/dev/null || true

    echo ">>> [2/6] Formatting target partitions..."
    # Format EFI only if not already vfat
    if [[ "$(blkid -o value -s TYPE "$EFI_PART" 2>/dev/null || true)" != "vfat" ]]; then
        mkfs.fat -F 32 -n NOTY-ESP "$EFI_PART" >/dev/null
    fi
    mkfs.ext4 -q -F -L notylinux "$ROOT_PART"
    if [[ -n "$HOME_PART" && "$HOME_FORMAT" == "yes" ]]; then
        mkfs.ext4 -q -F -L notyhome "$HOME_PART"
    fi
    if [[ -n "$SWAP_PART" ]]; then
        mkswap -L notyswap "$SWAP_PART" >/dev/null
    fi
fi

echo ">>> [3/6] Mounting target partitions..."
modprobe ext4 2>/dev/null || true
modprobe vfat 2>/dev/null || true
mkdir -p /mnt
mount -t ext4 "$ROOT_PART" /mnt
mkdir -p /mnt/boot/efi
mount -t vfat "$EFI_PART" /mnt/boot/efi
if [[ -n "$HOME_PART" ]]; then
    mkdir -p /mnt/home
    mount "$HOME_PART" /mnt/home
fi

echo ">>> [4/6] Copying NotyLinux rootfs to ${ROOT_PART}..."
for dir in boot etc root usr var; do
    [[ -e "/${dir}" ]] && cp -a "/${dir}" /mnt/
done
if [[ -z "$HOME_PART" && -d /home ]]; then
    cp -a /home /mnt/
elif [[ -n "$HOME_PART" && -d /home ]]; then
    cp -an /home/. /mnt/home/ 2>/dev/null || true
fi
for lnk in bin sbin lib lib64; do
    [[ -L "/${lnk}" ]] && cp -a "/${lnk}" /mnt/
done
mkdir -p /mnt/{dev,mnt,proc,run,sys,tmp,var/tmp}
chmod 1777 /mnt/tmp /mnt/var/tmp
chmod 0700 /mnt/root

echo ">>> [5/6] Configuring hostname, fstab, and user..."
echo "$TARGET_HOST" > /mnt/etc/hostname
cat > /mnt/etc/hosts <<EOF
127.0.0.1 localhost
127.0.1.1 ${TARGET_HOST}
::1       localhost
EOF

ROOT_UUID=$(blkid -o value -s UUID "$ROOT_PART" 2>/dev/null || true)
EFI_UUID=$(blkid -o value -s UUID "$EFI_PART" 2>/dev/null || true)
{
    if [[ -n "$ROOT_UUID" ]]; then
        echo "UUID=${ROOT_UUID}  /          ext4  defaults,relatime  0 1"
    else
        echo "LABEL=notylinux  /          ext4  defaults,relatime  0 1"
    fi
    if [[ -n "$EFI_UUID" ]]; then
        echo "UUID=${EFI_UUID}   /boot/efi  vfat  defaults           0 2"
    else
        echo "LABEL=NOTY-ESP   /boot/efi  vfat  defaults           0 2"
    fi
    if [[ -n "$HOME_PART" ]]; then
        HOME_UUID=$(blkid -o value -s UUID "$HOME_PART" 2>/dev/null || true)
        HOME_FS=$(blkid -o value -s TYPE "$HOME_PART" 2>/dev/null || echo ext4)
        [[ -n "$HOME_UUID" ]] && echo "UUID=${HOME_UUID}  /home      ${HOME_FS}  defaults,relatime  0 2"
    fi
    if [[ -n "$SWAP_PART" ]]; then
        SWAP_UUID=$(blkid -o value -s UUID "$SWAP_PART" 2>/dev/null || true)
        [[ -n "$SWAP_UUID" ]] && echo "UUID=${SWAP_UUID}  none       swap  sw                 0 0"
    fi
} > /mnt/etc/fstab

if [[ -n "$TARGET_USER" ]] && ! grep -q "^${TARGET_USER}:" /mnt/etc/passwd; then
    max_uid=$(awk -F: '$3 >= 1000 && $3 < 65000 && $3 > m { m = $3 } END { print (m ? m : 999) }' /mnt/etc/passwd)
    uid=$((max_uid + 1))
    echo "${TARGET_USER}:x:${uid}:" >> /mnt/etc/group
    echo "${TARGET_USER}:x:${uid}:${uid}:${TARGET_USER}:/home/${TARGET_USER}:/usr/bin/bash" >> /mnt/etc/passwd
    mkdir -p "/mnt/home/${TARGET_USER}"
    chown "${uid}:${uid}" "/mnt/home/${TARGET_USER}"
    for grp in wheel audio video input render; do
        awk -F: -v OFS=: -v g="$grp" -v u="$TARGET_USER" '$1 == g { $4 = ($4 == "" ? u : $4 "," u) } { print }' \
            /mnt/etc/group > /mnt/etc/group.tmp && mv -f /mnt/etc/group.tmp /mnt/etc/group
    done
fi

echo ">>> [6/6] Installing UEFI GRUB bootloader & initramfs..."
mkdir -p /mnt/boot/efi/EFI/BOOT
cp -f /usr/share/noty/BOOTX64.EFI /mnt/boot/efi/EFI/BOOT/BOOTX64.EFI
cp -f /usr/share/noty/disk-initramfs.cpio.gz /mnt/boot/initramfs.cpio.gz

sync
[[ -n "$HOME_PART" ]] && umount /mnt/home 2>/dev/null || true
umount /mnt/boot/efi
umount /mnt

echo ">>> Installation complete!"
if [[ -z "$AUTO_DISK" ]]; then
    whiptail --title "$TITLE" --msgbox \
        "NotyLinux has been successfully installed!\n\nRemove the Live ISO / USB and reboot." \
        10 56
fi
