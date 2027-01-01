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

# 0. Verify built grub.cfg uses Linux 7.0-compatible tickless nohz_full=1-N + rcu_nocbs=1-N + irqaffinity=0
STAGE_GRUB="$DIST_DIR/usb-boot-files/boot/grub/grub.cfg"
[[ -f "$STAGE_GRUB" ]] || { echo "Missing staged grub.cfg: $STAGE_GRUB" >&2; exit 1; }
grep -q "nohz_full=1-N" "$STAGE_GRUB" || { echo "[qemu-test] FAIL: grub.cfg missing nohz_full=1-N!" >&2; exit 1; }
grep -q "rcu_nocbs=1-N" "$STAGE_GRUB" || { echo "[qemu-test] FAIL: grub.cfg missing rcu_nocbs=1-N!" >&2; exit 1; }
grep -q "irqaffinity=0" "$STAGE_GRUB" || { echo "[qemu-test] FAIL: grub.cfg missing irqaffinity=0!" >&2; exit 1; }
if grep -Eq "nohz_full=1-63|rcu_nocbs=1-63" "$STAGE_GRUB"; then
    echo "[qemu-test] FAIL: grub.cfg still contains nohz_full=1-63 or rcu_nocbs=1-63 (rejected by Linux 7.0 on <64T CPUs)!" >&2
    exit 1
fi
if grep -Eq "isolcpus=.*,domain" "$STAGE_GRUB"; then
    echo "[qemu-test] FAIL: grub.cfg still contains isolcpus=...,domain!" >&2
    exit 1
fi
echo "[qemu-test] PASS: Staged grub.cfg verified (nohz_full=1-N + rcu_nocbs=1-N + irqaffinity=0, zero isolcpus domain trap)"

# 0b. Verify standalone BOOTX64.EFI has --disable-shim-lock (OBJ_TYPE_DISABLE_SHIM_LOCK=6) and NO broken 'set prefix=($root)' override!
STAGE_EFI="$DIST_DIR/usb-boot-files/EFI/BOOT/BOOTX64.EFI"
[[ -f "$STAGE_EFI" ]] || { echo "Missing staged BOOTX64.EFI: $STAGE_EFI" >&2; exit 1; }
python3 - "$STAGE_EFI" <<'PYEOF'
import struct, sys
data = open(sys.argv[1], "rb").read()
if b"set prefix=($root)" in data:
    print("[qemu-test] FAIL: BOOTX64.EFI still embeds 'set prefix=($root)' which breaks (memdisk)/boot/grub modules!", file=sys.stderr)
    sys.exit(1)
# GRUB core module header for --disable-shim-lock: OBJ_TYPE_DISABLE_SHIM_LOCK (6), size=8, right before OBJ_TYPE_PREFIX (3)
if struct.pack("<II", 6, 8) not in data:
    print("[qemu-test] FAIL: BOOTX64.EFI is missing OBJ_TYPE_DISABLE_SHIM_LOCK (--disable-shim-lock)!", file=sys.stderr)
    sys.exit(1)
print("[qemu-test] PASS: BOOTX64.EFI verified (--disable-shim-lock present, no 'set prefix=($root)' override)")
PYEOF

rm -rf "$WORK"
mkdir -p "$WORK/extracted"

# 1. Create dummy "Windows NVMe SSD" (16 MB with sentinel bytes) and record its SHA256
DUMMY_NVME="$WORK/dummy_windows_nvme.raw"
dd if=/dev/zero of="$DUMMY_NVME" bs=1M count=16 status=none
printf 'WINDOWS_NTFS_SENTINEL_DO_NOT_TOUCH_2026' | dd of="$DUMMY_NVME" bs=1 seek=4096 conv=notrunc status=none
NVME_SHA_BEFORE="$(sha256sum "$DUMMY_NVME" | awk '{print $1}')"

# 2. Create writable FAT32 UVDATA virtual USB disk (64M avoids FAT32 cluster warning)
#    and seed a tiny zstd-compressed gpu-runtime.sqfs so QEMU exercises the REAL RAM-staging
#    + loop squashfs mount + zero-busy-FD umount /mnt/usb codepath inside Linux 7.0!
UVDATA_DISK="$WORK/uvdata_usb.fat"
truncate -s 64M "$UVDATA_DISK"
mkfs.fat -F 32 -n "UVDATA" "$UVDATA_DISK" >/dev/null
if command -v mksquashfs >/dev/null 2>&1; then
    SQ_TEST_DIR="$WORK/gpu-rt-test"
    mkdir -p "$SQ_TEST_DIR/share/vulkan/icd.d"
    cat > "$SQ_TEST_DIR/manifest.json" <<'SQEOF'
{"schemaVersion": 1, "testPack": true, "components": ["zstd-squashfs-ram-stage-verify"]}
SQEOF
    mksquashfs "$SQ_TEST_DIR" "$WORK/gpu-runtime-test.sqfs" -comp zstd -noappend -quiet
    mmd -i "$UVDATA_DISK" ::/undervolty
    mcopy -i "$UVDATA_DISK" "$WORK/gpu-runtime-test.sqfs" ::/undervolty/gpu-runtime.sqfs
    echo "[qemu-test] Seeded tiny zstd gpu-runtime.sqfs on virtual UVDATA to verify live Linux 7.0 loop-squashfs RAM staging"
fi

# 3. Boot inside headless qemu-system-x86_64 (using direct kernel/initrd from the built ISO stage
#    so serial autotest runs deterministically, PLUS verify UEFI OVMF boot of the ISO/IMG structure!)
SERIAL_LOG="$WORK/qemu_serial.log"
echo "[qemu-test] Booting Undervolty USB (Linux $(basename "$VMLINUZ") + RAM initramfs + undervolty_smu.ko)..."

# Prefer KVM when usable; otherwise force deterministic single-threaded TCG to avoid QEMU MTTCG's
# x86 text_poke_bp (int3) TB-cache race on Linux 7.0 SMP boots!
if python3 -c 'import fcntl, os; fd=os.open("/dev/kvm", os.O_RDWR); fcntl.ioctl(fd, 0xAE00); os.close(fd)' 2>/dev/null; then
    ACCEL_ARG="-accel kvm"
    SB_MACHINE_ARG="-machine q35,smm=on -accel kvm"
else
    ACCEL_ARG="-accel tcg,thread=single"
    SB_MACHINE_ARG="-machine q35,smm=on -accel tcg,thread=single"
fi

timeout 300 qemu-system-x86_64 \
    $ACCEL_ARG \
    -m 2048M \
    -smp 4 \
    -nographic \
    -no-reboot \
    -kernel "$VMLINUZ" \
    -initrd "$INITRD" \
    -append "console=ttyS0,115200n8 panic=1 modprobe.blacklist=nvme irqaffinity=0 nohz_full=1-N rcu_nocbs=1-N undervolty.sim=1 undervolty.autotest=1" \
    -drive file="$DUMMY_NVME",if=none,id=nvme0,format=raw \
    -device nvme,drive=nvme0,serial=WINSSD001 \
    -device qemu-xhci,id=xhci \
    -drive file="$UVDATA_DISK",if=none,id=usb0,format=raw \
    -device usb-storage,bus=xhci.0,drive=usb0,removable=on \
    -netdev user,id=net0 \
    -device virtio-net-pci,netdev=net0 \
    </dev/null | tee "$SERIAL_LOG"

# 4. Verify in-VM test marker + clean /mnt/usb unmount (0 busy FDs even after gpu-runtime.sqfs RAM staging!)
if ! grep -q "UNDERVOLTY_QEMU_SELFTEST_PASS" "$SERIAL_LOG"; then
    echo "[qemu-test] FAIL: UNDERVOLTY_QEMU_SELFTEST_PASS marker not found in serial log!" >&2
    exit 1
fi
if ! grep -q "Cleanly unmounted /mnt/usb (0 busy FDs)" "$SERIAL_LOG"; then
    echo "[qemu-test] FAIL: /mnt/usb failed to cleanly unmount at shutdown (open FD held on UVDATA)!" >&2
    exit 1
fi
if command -v mksquashfs >/dev/null 2>&1; then
    if ! grep -q "RAM-staged zstd gpu-runtime.sqfs loop-mounted cleanly" "$SERIAL_LOG"; then
        echo "[qemu-test] FAIL: gpu-runtime.sqfs RAM-staging / loop-squashfs mount did not pass in QEMU!" >&2
        exit 1
    fi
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

# 7. Real End-to-End UEFI OVMF -> GPT ESP -> BOOTX64.EFI -> GRUB -> Linux -> UVDATA Boot Verification!
OVMF_CODE="/usr/share/OVMF/OVMF_CODE_4M.fd"
OVMF_VARS="/usr/share/OVMF/OVMF_VARS_4M.fd"
[[ -f "$OVMF_CODE" ]] || OVMF_CODE="/usr/share/OVMF/OVMF_CODE.fd"
if [[ -f "$OVMF_CODE" && -f "$IMG_PATH" ]]; then
    echo "[qemu-test] Verifying REAL UEFI OVMF -> BOOTX64.EFI -> GRUB -> Linux -> UVDATA boot on dual-partition IMG..."
    parted -s "$IMG_PATH" print | grep -q "UVDATA"
    xorriso -indev "$ISO_PATH" -find / -name 'vmlinuz' 2>/dev/null | grep -q '/boot/vmlinuz'
    xorriso -indev "$ISO_PATH" -find / -name 'initramfs.img' 2>/dev/null | grep -q '/boot/initramfs.img'
    xorriso -indev "$ISO_PATH" -find / -name '.undervolty-usb-boot' 2>/dev/null | grep -q '/boot/.undervolty-usb-boot'

    # Copy IMG, patch ::/boot/grub/grub.cfg on UVBOOT (Partition 1 @ 1 MiB) to auto-select serial autotest entry
    UEFI_IMG="$WORK/uefi_test.img"
    UEFI_VARS="$WORK/ovmf_vars.fd"
    UEFI_LOG="$WORK/qemu_uefi_boot.log"
    cp "$IMG_PATH" "$UEFI_IMG"
    [[ -f "$OVMF_VARS" ]] && cp "$OVMF_VARS" "$UEFI_VARS"

    # Extract Partition 1 offset/size (1 MiB..BOOT_MB) via parted, verify grub.cfg scheduler args inside IMG,
    # then update grub.cfg to default=2 timeout=1 for unattended UEFI boot autotest
    P1_OFF=$(( 1024 * 1024 ))
    mtype -i "${UEFI_IMG}@@${P1_OFF}" ::/boot/grub/grub.cfg > "$WORK/img_grub.cfg"
    grep -q "nohz_full=1-N" "$WORK/img_grub.cfg" || { echo "[qemu-test] FAIL: IMG grub.cfg missing nohz_full=1-N!" >&2; exit 1; }
    grep -q "rcu_nocbs=1-N" "$WORK/img_grub.cfg" || { echo "[qemu-test] FAIL: IMG grub.cfg missing rcu_nocbs=1-N!" >&2; exit 1; }
    grep -q "irqaffinity=0" "$WORK/img_grub.cfg" || { echo "[qemu-test] FAIL: IMG grub.cfg missing irqaffinity=0!" >&2; exit 1; }
    if grep -Eq "nohz_full=1-63|rcu_nocbs=1-63" "$WORK/img_grub.cfg"; then
        echo "[qemu-test] FAIL: IMG grub.cfg still contains nohz_full=1-63 or rcu_nocbs=1-63!" >&2
        exit 1
    fi
    if grep -Eq "isolcpus=.*,domain" "$WORK/img_grub.cfg"; then
        echo "[qemu-test] FAIL: IMG grub.cfg still contains isolcpus=...,domain!" >&2
        exit 1
    fi
    echo "[qemu-test] PASS: Dual-partition IMG UVBOOT grub.cfg verified (nohz_full=1-N + rcu_nocbs=1-N + irqaffinity=0, no isolcpus domain)"
    sed 's/^set default=0/set default=2/; s/^set timeout=4/set timeout=1/' "$WORK/img_grub.cfg" > "$WORK/uefi_grub.cfg"
    mcopy -o -i "${UEFI_IMG}@@${P1_OFF}" "$WORK/uefi_grub.cfg" ::/boot/grub/grub.cfg

    UEFI_BIOS_ARGS=(-bios "$OVMF_CODE")
    if [[ -f "$UEFI_VARS" ]]; then
        UEFI_BIOS_ARGS=(
            -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
            -drive "if=pflash,format=raw,file=$UEFI_VARS"
        )
    fi

    timeout 300 qemu-system-x86_64 \
        $ACCEL_ARG \
        -m 2048M \
        -smp 4 \
        -nographic \
        -no-reboot \
        "${UEFI_BIOS_ARGS[@]}" \
        -drive file="$DUMMY_NVME",if=none,id=nvme0,format=raw \
        -device nvme,drive=nvme0,serial=WINSSD001 \
        -device qemu-xhci,id=xhci \
        -drive file="$UEFI_IMG",if=none,id=usbimg,format=raw \
        -device usb-storage,bus=xhci.0,drive=usbimg,removable=on \
        -netdev user,id=net0 \
        -device virtio-net-pci,netdev=net0 \
        </dev/null | tee "$UEFI_LOG"

    if ! grep -q "UNDERVOLTY_QEMU_SELFTEST_PASS" "$UEFI_LOG"; then
        echo "[qemu-test] FAIL: Real OVMF UEFI boot of undervolty-usb-x86_64.img did NOT reach UNDERVOLTY_QEMU_SELFTEST_PASS!" >&2
        exit 1
    fi

    NVME_SHA_UEFI="$(sha256sum "$DUMMY_NVME" | awk '{print $1}')"
    if [[ "$NVME_SHA_BEFORE" != "$NVME_SHA_UEFI" ]]; then
        echo "[qemu-test] FAIL: Dummy NVMe SHA256 changed during OVMF UEFI boot!" >&2
        exit 1
    fi

    # Verify Partition 2 (UVDATA) inside the GPT image received the exported receipt!
    P2_START_B=$(parted -s -m "$UEFI_IMG" unit B print | awk -F: '$1=="2"{gsub("B","",$2); print $2}')
    mdir -i "${UEFI_IMG}@@${P2_START_B}" ::/undervolty/ | grep -qi "qemu_selftest_receipt" || \
        mtype -i "${UEFI_IMG}@@${P2_START_B}" ::/undervolty/qemu_selftest_receipt.json >/dev/null
    echo "[qemu-test] PASS: FULL UEFI OVMF -> BOOTX64.EFI -> GRUB -> Linux -> Ring-0 kmod -> UVDATA GPT persistence verified!"

    # 8. Also verify booting under Secure-Boot-capable OVMF firmware (OVMF_CODE_4M.secboot.fd + OVMF_VARS_4M.fd)
    #    to guard against GRUB 2.12 "shim_lock protocol not found." regressions on ASUS/AM5 UEFI boards!
    OVMF_SB_CODE="/usr/share/OVMF/OVMF_CODE_4M.secboot.fd"
    if [[ -f "$OVMF_SB_CODE" && -f "$OVMF_VARS" ]]; then
        echo "[qemu-test] Verifying OVMF Secure-Boot-capable firmware (OVMF_CODE_4M.secboot.fd) -> BOOTX64.EFI -> GRUB -> Linux..."
        UEFI_SB_VARS="$WORK/ovmf_sb_vars.fd"
        UEFI_SB_IMG="$WORK/uefi_sb_test.img"
        UEFI_SB_LOG="$WORK/qemu_uefi_secboot_firmware.log"
        cp "$OVMF_VARS" "$UEFI_SB_VARS"
        cp "$IMG_PATH" "$UEFI_SB_IMG"
        mcopy -o -i "${UEFI_SB_IMG}@@${P1_OFF}" "$WORK/uefi_grub.cfg" ::/boot/grub/grub.cfg
        timeout 360 qemu-system-x86_64 \
            $SB_MACHINE_ARG \
            -m 2048M \
            -smp 4 \
            -nographic \
            -no-reboot \
            -global driver=cfi.pflash01,property=secure,value=on \
            -drive "if=pflash,format=raw,readonly=on,file=$OVMF_SB_CODE" \
            -drive "if=pflash,format=raw,file=$UEFI_SB_VARS" \
            -drive file="$DUMMY_NVME",if=none,id=nvme0,format=raw \
            -device nvme,drive=nvme0,serial=WINSSD001 \
            -device qemu-xhci,id=xhci \
            -drive file="$UEFI_SB_IMG",if=none,id=usbimg,format=raw \
            -device usb-storage,bus=xhci.0,drive=usbimg,removable=on \
            -netdev user,id=net0 \
            -device virtio-net-pci,netdev=net0 \
            </dev/null | tee "$UEFI_SB_LOG"

        if grep -qi "shim_lock protocol not found" "$UEFI_SB_LOG"; then
            echo "[qemu-test] FAIL: GRUB hit 'shim_lock protocol not found' under OVMF_CODE_4M.secboot.fd!" >&2
            exit 1
        fi
        if ! grep -q "UNDERVOLTY_QEMU_SELFTEST_PASS" "$UEFI_SB_LOG"; then
            echo "[qemu-test] FAIL: OVMF_CODE_4M.secboot.fd boot did NOT reach UNDERVOLTY_QEMU_SELFTEST_PASS!" >&2
            exit 1
        fi
        echo "[qemu-test] PASS: OVMF_CODE_4M.secboot.fd -> BOOTX64.EFI (--disable-shim-lock) -> GRUB -> Linux verified!"
    fi
fi

echo "[qemu-test] ALL QEMU END-TO-END CHECKS PASSED!"
