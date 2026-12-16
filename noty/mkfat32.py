#!/usr/bin/env python3
"""
mkfat32.py - Minimal zero-dependency FAT32 image builder for a single UEFI bootloader file.
Creates a FAT32 partition image containing /EFI/BOOT/BOOTX64.EFI without root or mtools.
"""

import math
import os
import struct
import sys


def make_dirent(name11: bytes, attr: int, cluster: int, size: int) -> bytes:
    return struct.pack(
        "<11sBBBHHHHHHHL",
        name11,
        attr,
        0,      # ntres
        0,      # crt_time_tenth
        0, 0,   # crt_time, crt_date
        0,      # lst_acc_date
        (cluster >> 16) & 0xFFFF,
        0, 0,   # wrt_time, wrt_date
        cluster & 0xFFFF,
        size,
    )


def build_fat32_esp(efi_binary_path: str, out_img_path: str, size_mb: int = 32):
    with open(efi_binary_path, "rb") as f:
        efi_data = f.read()

    bps = 512
    spc = 1  # 512 bytes per cluster (>= 65525 clusters -> valid FAT32 for >= 33 MiB)
    if size_mb < 34:
        size_mb = 34  # ensure > 65525 clusters for strict FAT32 compliance
    total_sectors = (size_mb * 1024 * 1024) // bps
    reserved_sectors = 32
    num_fats = 2

    # Compute FAT size in sectors
    data_sectors_est = total_sectors - reserved_sectors
    fat_sectors = math.ceil((data_sectors_est * 4) / bps)
    # Recompute with actual fat_sectors
    data_sectors = total_sectors - reserved_sectors - num_fats * fat_sectors
    num_clusters = data_sectors // spc
    assert num_clusters >= 65525, f"Too few clusters ({num_clusters}) for FAT32"

    # Cluster layout:
    # 2 = root dir (/)
    # 3 = /EFI
    # 4 = /EFI/BOOT
    # 5..N = /EFI/BOOT/BOOTX64.EFI
    efi_clusters = max(1, math.ceil(len(efi_data) / (bps * spc)))

    img = bytearray(total_sectors * bps)

    # Boot sector (VBR)
    vbr = bytearray(bps)
    vbr[0:3] = b"\xEB\x58\x90"
    vbr[3:11] = b"NOTYFAT3"
    struct.pack_into("<H", vbr, 11, bps)
    vbr[13] = spc
    struct.pack_into("<H", vbr, 14, reserved_sectors)
    vbr[16] = num_fats
    struct.pack_into("<H", vbr, 17, 0)
    struct.pack_into("<H", vbr, 19, 0)
    vbr[21] = 0xF8
    struct.pack_into("<H", vbr, 22, 0)
    struct.pack_into("<H", vbr, 24, 63)
    struct.pack_into("<H", vbr, 26, 255)
    struct.pack_into("<I", vbr, 28, 0)
    struct.pack_into("<I", vbr, 32, total_sectors)
    struct.pack_into("<I", vbr, 36, fat_sectors)
    struct.pack_into("<H", vbr, 40, 0)
    struct.pack_into("<H", vbr, 42, 0)
    struct.pack_into("<I", vbr, 44, 2)  # root cluster
    struct.pack_into("<H", vbr, 48, 1)  # FSInfo sector
    struct.pack_into("<H", vbr, 50, 6)  # backup boot sector
    vbr[64] = 0x80
    vbr[66] = 0x29
    struct.pack_into("<I", vbr, 67, 0x4E4F5459)  # volume id "NOTY"
    vbr[71:82] = b"NOTY-ESP   "
    vbr[82:90] = b"FAT32   "
    vbr[510:512] = b"\x55\xAA"

    img[0:bps] = vbr
    img[6 * bps : 7 * bps] = vbr

    # FSInfo sector (sector 1)
    fsi = bytearray(bps)
    struct.pack_into("<I", fsi, 0, 0x41615252)
    struct.pack_into("<I", fsi, 484, 0x61417272)
    struct.pack_into("<I", fsi, 488, num_clusters - (3 + efi_clusters))
    struct.pack_into("<I", fsi, 492, 5 + efi_clusters)
    struct.pack_into("<H", fsi, 510, 0xAA55)
    img[bps : 2 * bps] = fsi

    # Build FAT
    fat = bytearray(fat_sectors * bps)
    struct.pack_into("<I", fat, 0 * 4, 0x0FFFFFF8)
    struct.pack_into("<I", fat, 1 * 4, 0x0FFFFFFF)
    struct.pack_into("<I", fat, 2 * 4, 0x0FFFFFFF)  # /
    struct.pack_into("<I", fat, 3 * 4, 0x0FFFFFFF)  # /EFI
    struct.pack_into("<I", fat, 4 * 4, 0x0FFFFFFF)  # /EFI/BOOT
    for i in range(efi_clusters):
        c = 5 + i
        nxt = (c + 1) if (i + 1 < efi_clusters) else 0x0FFFFFFF
        struct.pack_into("<I", fat, c * 4, nxt)

    fat1_off = reserved_sectors * bps
    fat2_off = (reserved_sectors + fat_sectors) * bps
    img[fat1_off : fat1_off + len(fat)] = fat
    img[fat2_off : fat2_off + len(fat)] = fat

    data_off = (reserved_sectors + num_fats * fat_sectors) * bps

    def cluster_off(c: int) -> int:
        return data_off + (c - 2) * bps * spc

    # Cluster 2: root directory -> volume label + EFI/
    root_dir = (
        make_dirent(b"NOTY-ESP   ", 0x08, 0, 0)
        + make_dirent(b"EFI        ", 0x10, 3, 0)
    )
    img[cluster_off(2) : cluster_off(2) + len(root_dir)] = root_dir

    # Cluster 3: /EFI -> . , .. , BOOT/
    efi_dir = (
        make_dirent(b".          ", 0x10, 3, 0)
        + make_dirent(b"..         ", 0x10, 0, 0)
        + make_dirent(b"BOOT       ", 0x10, 4, 0)
    )
    img[cluster_off(3) : cluster_off(3) + len(efi_dir)] = efi_dir

    # Cluster 4: /EFI/BOOT -> . , .. , BOOTX64.EFI
    boot_dir = (
        make_dirent(b".          ", 0x10, 4, 0)
        + make_dirent(b"..         ", 0x10, 3, 0)
        + make_dirent(b"BOOTX64 EFI", 0x20, 5, len(efi_data))
    )
    img[cluster_off(4) : cluster_off(4) + len(boot_dir)] = boot_dir

    # Cluster 5..: BOOTX64.EFI payload
    img[cluster_off(5) : cluster_off(5) + len(efi_data)] = efi_data

    os.makedirs(os.path.dirname(os.path.abspath(out_img_path)), exist_ok=True)
    with open(out_img_path, "wb") as out:
        out.write(img)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print(f"Usage: {sys.argv[0]} <BOOTX64.EFI> <esp.img> [size_mb]", file=sys.stderr)
        sys.exit(1)
    size = int(sys.argv[3]) if len(sys.argv) > 3 else 36
    build_fat32_esp(sys.argv[1], sys.argv[2], size)
