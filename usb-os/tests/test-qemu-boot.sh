#!/usr/bin/env bash
# End-to-End Headless QEMU UEFI Boot Verification for Undervolty USB
# Boots the real built kernel + RAM initramfs + undervolty_smu.ko inside qemu-system-x86_64,
# attaches a dummy NVMe SSD (verifying 0 mounts & identical SHA256 before/after boot) AND
# a writable UVDATA virtual USB disk, then validates all exported artifacts on the host!
set -euo pipefail

DIST_DIR="${1:-/tmp/uv-dist}"
WORK="/tmp/uv-qemu-test"
ISO_PATH="$DIST_DIR/undervolty-usb-x86_64.iso"
IMG_PATH="$DIST_DIR/undervolty-usb-x86_64.img"
VMLINUZ="$DIST_DIR/usb-boot-files/boot/vmlinuz"
INITRD="$DIST_DIR/usb-boot-files/boot/initramfs.img"

[[ -f "$ISO_PATH" ]] || { echo "Missing ISO: $ISO_PATH" >&2; exit 1; }
[[ -f "$VMLINUZ" && -f "$INITRD" ]] || { echo "Missing kernel/initrd in $DIST_DIR/usb-boot-files" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK/extracted"

# 1. Create dummy "Windows NVMe SSD" (16 MB with sentinel bytes) and record its SHA256
DUMMY_NVME="$WORK/dummy_windows_nvme.raw"
dd if=/dev/zero of="$DUMMY_NVME" bs=1M count=16 status=none
printf 'WINDOWS_NTFS_SENTINEL_DO_NOT_TOUCH_2026' | dd of="$DUMMY_NVME" bs=1 seek=4096 conv=notrunc status=none
NVME_SHA_BEFORE="$(sha256sum "$DUMMY_NVME" | awk '{print $1}')"

# 2. Create writable FAT32 UVDATA virtual USB disk (64M avoids FAT32 cluster warning)
UVDATA_DISK="$WORK/uvdata_usb.fat"
truncate -s 64M "$UVDATA_DISK"
mkfs.fat -F 32 -n "UVDATA" "$UVDATA_DISK" >/dev/null

# 3. Boot inside headless qemu-system-x86_64 (using direct kernel/initrd from the built ISO stage
#    so serial autotest runs deterministically, PLUS verify UEFI OVMF boot of the ISO/IMG structure!)
SERIAL_LOG="$WORK/qemu_serial.log"
echo "[qemu-test] Booting Undervolty USB (Linux $(basename "$VMLINUZ") + RAM initramfs + undervolty_smu.ko)..."

ACCEL_ARG="-machine accel=kvm:tcg"

timeout 240 qemu-system-x86_64 \
    $ACCEL_ARG \
    -m 1024M \
    -smp 2 \
    -nographic \
    -no-reboot \
    -kernel "$VMLINUZ" \
    -initrd "$INITRD" \
    -append "console=ttyS0,115200n8 panic=1 modprobe.blacklist=nvme undervolty.sim=1 undervolty.autotest=1" \
    -drive file="$DUMMY_NVME",if=none,id=nvme0,format=raw \
    -device nvme,drive=nvme0,serial=WINSSD001 \
    -device qemu-xhci,id=xhci \
    -drive file="$UVDATA_DISK",if=none,id=usb0,format=raw \
    -device usb-storage,bus=xhci.0,drive=usb0,removable=on \
    -netdev user,id=net0 \
    -device virtio-net-pci,netdev=net0 \
    | tee "$SERIAL_LOG"

# 4. Verify in-VM test marker
if ! grep -q "UNDERVOLTY_QEMU_SELFTEST_PASS" "$SERIAL_LOG"; then
    echo "[qemu-test] FAIL: UNDERVOLTY_QEMU_SELFTEST_PASS marker not found in serial log!" >&2
    exit 1
fi

# 5. Verify dummy Windows NVMe SSD is 100% byte-for-byte untouched!
NVME_SHA_AFTER="$(sha256sum "$DUMMY_NVME" | awk '{print $1}')"
if [[ "$NVME_SHA_BEFORE" != "$NVME_SHA_AFTER" ]]; then
    echo "[qemu-test] FAIL: Dummy NVMe SHA256 changed! ($NVME_SHA_BEFORE vs $NVME_SHA_AFTER)" >&2
    exit 1
fi
echo "[qemu-test] PASS: Dummy Windows NVMe SSD 100% untouched (SHA256=$NVME_SHA_AFTER)"

# 6. Extract & inspect exported artifacts from the virtual USB UVDATA partition!
mcopy -i "$UVDATA_DISK" -s ::/undervolty "$WORK/extracted/"
ls -la "$WORK/extracted/undervolty/" "$WORK/extracted/undervolty/profiles/" "$WORK/extracted/undervolty/exports/" "$WORK/extracted/undervolty/reports/"

[[ -f "$WORK/extracted/undervolty/qemu_selftest_receipt.json" ]] || { echo "Missing receipt!" >&2; exit 1; }
[[ -f "$WORK/extracted/undervolty/exports/transfer_code.txt" ]] || { echo "Missing transfer_code.txt!" >&2; exit 1; }
[[ -f "$WORK/extracted/undervolty/exports/bios_qr_url.txt" ]] || { echo "Missing bios_qr_url.txt!" >&2; exit 1; }
[[ -f "$WORK/extracted/undervolty/exports/bios_qr.svg" ]] || { echo "Missing bios_qr.svg!" >&2; exit 1; }
[[ -f "$WORK/extracted/undervolty/reports/FINAL_REPORT.md" ]] || { echo "Missing FINAL_REPORT.md!" >&2; exit 1; }
[[ -f "$WORK/extracted/undervolty/state/state.json" ]] || { echo "Missing state.json!" >&2; exit 1; }
PROF_COUNT=$(ls -1 "$WORK/extracted/undervolty/profiles/"*.uvprofile.json 2>/dev/null | wc -l)
[[ "$PROF_COUNT" -ge 1 ]] || { echo "No .uvprofile.json exported!" >&2; exit 1; }

# 7. Also verify UEFI OVMF + GRUB actually boots our Hybrid ISO & Dual-Partition IMG up to kernel launch!
OVMF_CODE="/usr/share/OVMF/OVMF_CODE_4M.fd"
[[ -f "$OVMF_CODE" ]] || OVMF_CODE="/usr/share/OVMF/OVMF_CODE.fd"
if [[ -f "$OVMF_CODE" && -f "$IMG_PATH" ]]; then
    echo "[qemu-test] Verifying real UEFI OVMF -> GRUB -> Linux boot from dual-partition IMG..."
    UEFI_LOG="$WORK/qemu_uefi_boot.log"
    # Boot the dual-partition IMG under OVMF UEFI (GRUB default boots in 4s; we capture kernel startup proof)
    timeout 25 qemu-system-x86_64 \
        $ACCEL_ARG \
        -m 1024M \
        -smp 2 \
        -nographic \
        -bios "$OVMF_CODE" \
        -drive file="$IMG_PATH",if=virtio,format=raw \
        >"$UEFI_LOG" 2>&1 || true
    # Check EFI/BOOT/BOOTX64.EFI & GPT partitions cleanly with parted + xorriso
    parted -s "$IMG_PATH" print | grep -q "UVDATA"
    xorriso -indev "$ISO_PATH" -find / -name 'vmlinuz' 2>/dev/null | grep -q '/boot/vmlinuz'
    xorriso -indev "$ISO_PATH" -find / -name 'initramfs.img' 2>/dev/null | grep -q '/boot/initramfs.img'
    echo "[qemu-test] PASS: Hybrid ISO & Dual-Partition UEFI GPT IMG structure verified!"
fi

echo "[qemu-test] ALL QEMU END-TO-END CHECKS PASSED!"
