#!/usr/bin/env bash
# Undervolty USB — Reproducible Bootable AM5 Layer-0 ISO & Dual-Partition USB Image Builder
# Runs in WSL2 Ubuntu 24.04+ or native Linux x86-64.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USB_OS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${OUT_DIR:-$USB_OS_DIR/dist}"
WORK_DIR="${WORK_DIR:-/tmp/undervolty-usb-build}"
BUNDLE_STRESSERS=0
INCLUDE_WIFI_FW=0
INCLUDE_GPU_RUNTIME=0
NVIDIA_BRANCH=""
STRESSERS_DIR=""
INSTALL_DEPS=0
INSTALL_QEMU=0
BUILD_IMG=1
KVER=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out-dir)               OUT_DIR="$2"; shift 2 ;;
        --work-dir)              WORK_DIR="$2"; shift 2 ;;
        --kver)                  KVER="$2"; shift 2 ;;
        --stressers-dir)         STRESSERS_DIR="$2"; shift 2 ;;
        --bundle-stressers)      BUNDLE_STRESSERS=1; shift ;;
        --include-wifi-firmware) INCLUDE_WIFI_FW=1; shift ;;
        --include-gpu-runtime)   INCLUDE_GPU_RUNTIME=1; shift ;;
        --nvidia-branch)         NVIDIA_BRANCH="$2"; shift 2 ;;
        --install-deps)          INSTALL_DEPS=1; shift ;;
        --install-qemu)          INSTALL_QEMU=1; shift ;;
        --iso-only)              BUILD_IMG=0; shift ;;
        -h|--help)
            echo "Usage: $0 [--out-dir DIR] [--kver VER] [--stressers-dir DIR] [--bundle-stressers] [--include-wifi-firmware] [--include-gpu-runtime] [--nvidia-branch 595] [--install-deps] [--install-qemu] [--iso-only]"
            exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
done

log() { echo "[build-iso] $*"; }

if [[ "$INSTALL_DEPS" == "1" ]]; then
    log "Installing build dependencies via apt-get..."
    EXTRA_PKGS=""
    if [[ "$INCLUDE_WIFI_FW" == "1" ]]; then
        EXTRA_PKGS="$EXTRA_PKGS linux-firmware"
    fi
    if [[ "$INSTALL_QEMU" == "1" ]]; then
        EXTRA_PKGS="$EXTRA_PKGS qemu-system-x86 ovmf"
    fi
    if [[ "$INCLUDE_GPU_RUNTIME" == "1" ]]; then
        EXTRA_PKGS="$EXTRA_PKGS squashfs-tools libvulkan1 libx11-6 libx11-xcb1 libxext6 libxcb-dri3-0 libxcb-present0 libxcb-glx0 libxcb-randr0 libxcb-sync1 libxcb-xfixes0"
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential bc bison flex libelf-dev libssl-dev dwarves xz-utils libgmp10 \
        xorriso grub-efi-amd64-bin grub-pc-bin grub-common mtools dosfstools \
        parted cpio zstd busybox-static kmod iproute2 iw wpasupplicant ca-certificates curl \
        $EXTRA_PKGS
    if apt-cache show linux-generic-hwe-24.04 >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends linux-generic-hwe-24.04
    else
        KERNEL_PKGS="linux-image-generic linux-headers-generic"
        if apt-cache show linux-modules-extra-generic >/dev/null 2>&1; then
            KERNEL_PKGS="$KERNEL_PKGS linux-modules-extra-generic"
        fi
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $KERNEL_PKGS
    fi
elif [[ "$INSTALL_QEMU" == "1" ]]; then
    log "Installing QEMU + OVMF dependencies via apt-get..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends qemu-system-x86 ovmf
fi

# Auto-detect newest installed x86-64 kernel with matching headers & /boot/vmlinuz-*
if [[ -z "$KVER" ]]; then
    for vmlinuz in $(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V -r); do
        cand="${vmlinuz#/boot/vmlinuz-}"
        if [[ -d "/lib/modules/$cand/build" ]]; then
            KVER="$cand"
            break
        fi
    done
fi
if [[ -z "$KVER" || ! -f "/boot/vmlinuz-$KVER" || ! -d "/lib/modules/$KVER/build" ]]; then
    echo "ERROR: No target Linux kernel + headers found in /boot and /lib/modules." >&2
    echo "Run with --install-deps (or install linux-generic-hwe-24.04 / linux-image-generic + linux-headers-generic)." >&2
    exit 1
fi

log "Target kernel: $KVER"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/kmod" "$WORK_DIR/tools" "$WORK_DIR/initramfs" "$WORK_DIR/iso/boot/grub" "$OUT_DIR"

# 1. Compile custom Ring-0 Linux kernel module (undervolty_smu.ko)
log "Compiling Ring-0 undervolty_smu.ko against $KVER..."
cp -a "$USB_OS_DIR/kmod/"* "$WORK_DIR/kmod/"
make -C "$WORK_DIR/kmod" KVER="$KVER" KDIR="/lib/modules/$KVER/build"
modinfo "$WORK_DIR/kmod/undervolty_smu.ko" | grep -E '^(filename|version|description|vermagic):'

# 2. Compile native C userspace hardware & GPU stress controllers (uv-hwctl + uv-gpustress) with -Werror
log "Compiling native uv-hwctl & uv-gpustress (-O2 -Wall -Wextra -Werror)..."
cp -a "$USB_OS_DIR/tools/"* "$WORK_DIR/tools/"
make -C "$WORK_DIR/tools"
"$WORK_DIR/tools/uv-hwctl" --help >/dev/null
"$WORK_DIR/tools/uv-gpustress" --selftest >/dev/null

# 3. Assemble ultra-fast RAM-resident initramfs
ROOT="$WORK_DIR/initramfs"
mkdir -p \
    "$ROOT/bin" "$ROOT/sbin" "$ROOT/usr/bin" "$ROOT/usr/sbin" "$ROOT/usr/local/bin" \
    "$ROOT/usr/share/undervolty" "$ROOT/opt/undervolty/app" "$ROOT/opt/undervolty/stressers" \
    "$ROOT/etc" "$ROOT/root" "$ROOT/proc" "$ROOT/sys" "$ROOT/dev" "$ROOT/tmp" "$ROOT/run" "$ROOT/mnt/usb" \
    "$ROOT/lib/modules/$KVER/extra" "$ROOT/lib64"

# BusyBox static + applets
cp -a "$(command -v busybox)" "$ROOT/bin/busybox"
chmod 0755 "$ROOT/bin/busybox"
for app in sh ash ls cat cp mv rm mkdir rmdir ln chmod chown mount umount mknod losetup sync sleep grep sed awk cut tr \
           head tail sort uniq find xargs ps kill pkill pidof df du free dmesg uname hostname \
           udhcpc ifconfig ping poweroff reboot clear reset tput stty wc env which id; do
    ln -sf /bin/busybox "$ROOT/bin/$app"
done

# Helper to copy ELF binary + its required shared libraries + dynamic linker cleanly
copy_elf_with_libs() {
    local bin="$1"
    local dest="$2"
    mkdir -p "$(dirname "$ROOT$dest")"
    cp -L "$bin" "$ROOT$dest"
    chmod 0755 "$ROOT$dest"
    ldd "$bin" 2>/dev/null | awk '/=> \//{print $3} /^[[:space:]]*\//{print $1}' | sort -u | while read -r lib; do
        [[ -f "$lib" ]] || continue
        local ldir
        ldir="$(dirname "$lib")"
        mkdir -p "$ROOT$ldir"
        cp -nL "$lib" "$ROOT$lib" 2>/dev/null || true
    done
}

# Ensure x86-64 ELF dynamic linker is always present
if [[ -f /lib64/ld-linux-x86-64.so.2 ]]; then
    mkdir -p "$ROOT/lib64"
    cp -L /lib64/ld-linux-x86-64.so.2 "$ROOT/lib64/ld-linux-x86-64.so.2"
fi

# Copy uv-hwctl, uv-gpustress, blkid (util-linux), fsck.fat (dosfstools), kmod (modprobe/insmod/depmod), ip, iw, wpa_supplicant, python3
copy_elf_with_libs "$WORK_DIR/tools/uv-hwctl" "/usr/local/bin/uv-hwctl"
copy_elf_with_libs "$WORK_DIR/tools/uv-gpustress" "/usr/local/bin/uv-gpustress"
if [[ -f /usr/lib/x86_64-linux-gnu/libvulkan.so.1 ]]; then
    mkdir -p "$ROOT/usr/lib/x86_64-linux-gnu"
    cp -nL /usr/lib/x86_64-linux-gnu/libvulkan.so.1 "$ROOT/usr/lib/x86_64-linux-gnu/libvulkan.so.1" 2>/dev/null || true
fi
copy_elf_with_libs "$(command -v blkid)" "/sbin/blkid"
if command -v fsck.fat >/dev/null 2>&1; then
    copy_elf_with_libs "$(command -v fsck.fat)" "/sbin/fsck.fat"
    ln -sf /sbin/fsck.fat "$ROOT/sbin/dosfsck"
fi
if command -v fsck.exfat >/dev/null 2>&1; then
    copy_elf_with_libs "$(command -v fsck.exfat)" "/sbin/fsck.exfat"
fi
copy_elf_with_libs "$(command -v kmod)" "/bin/kmod"
for klink in insmod rmmod lsmod modprobe modinfo depmod; do
    ln -sf /bin/kmod "$ROOT/sbin/$klink"
done
for netbin in ip iw wpa_supplicant; do
    if command -v "$netbin" >/dev/null 2>&1; then
        copy_elf_with_libs "$(command -v "$netbin")" "/usr/sbin/$netbin"
    fi
done

# Copy Python 3 + minimal stdlib (pure-stdlib app, zero pip bloat!)
PYBIN="$(readlink -f "$(command -v python3)")"
PYVER="$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
log "Bundling Python $PYVER runtime into RAM rootfs..."
copy_elf_with_libs "$PYBIN" "/usr/bin/python3"
ln -sf /usr/bin/python3 "$ROOT/usr/bin/python$PYVER"

PYSTD="/usr/lib/python$PYVER"
mkdir -p "$ROOT$PYSTD"
cp -a "$PYSTD/"*.py "$ROOT$PYSTD/" 2>/dev/null || true
for subdir in encodings importlib collections http urllib json email logging re xml html pathlib ctypes lib-dynload; do
    if [[ -d "$PYSTD/$subdir" ]]; then
        cp -a "$PYSTD/$subdir" "$ROOT$PYSTD/"
    fi
done
# Copy shared libs needed by python lib-dynload modules (zlib, ssl, etc.)
find "$ROOT$PYSTD/lib-dynload" -name '*.so' 2>/dev/null | while read -r so; do
    ldd "$so" 2>/dev/null | awk '/=> \//{print $3}' | sort -u | while read -r lib; do
        [[ -f "$lib" ]] || continue
        mkdir -p "$ROOT$(dirname "$lib")"
        cp -nL "$lib" "$ROOT$lib" 2>/dev/null || true
    done
done
# Strip __pycache__ / test bloat to keep initramfs super fast
find "$ROOT$PYSTD" -type d \( -name test -o -name tests -o -name __pycache__ \) -exec rm -rf {} + 2>/dev/null || true

# Copy Undervolty USB Python application suite + init scripts (strip any CRLF defensively)
cp -a "$USB_OS_DIR/app/"*.py "$ROOT/opt/undervolty/app/"
cp -a "$USB_OS_DIR/app/undervolty_gpu.py" "$ROOT/opt/undervolty/app/undervolty_gpu.py"
cp -a "$USB_OS_DIR/app/undervolty_gpu_orchestrator.py" "$ROOT/opt/undervolty/app/undervolty_gpu_orchestrator.py"
sed -i 's/\r$//' "$ROOT/opt/undervolty/app/"*.py
chmod 0755 "$ROOT/opt/undervolty/app/"*.py
cp -a "$USB_OS_DIR/init/init" "$ROOT/init"
sed -i 's/\r$//' "$ROOT/init"
chmod 0755 "$ROOT/init"
cp -a "$USB_OS_DIR/init/udhcpc.script" "$ROOT/usr/share/undervolty/udhcpc.script"
sed -i 's/\r$//' "$ROOT/usr/share/undervolty/udhcpc.script"
chmod 0755 "$ROOT/usr/share/undervolty/udhcpc.script"

# Seed essential device nodes before devtmpfs mounts
mknod -m 622 "$ROOT/dev/console" c 5 1 2>/dev/null || true
mknod -m 666 "$ROOT/dev/null" c 1 3 2>/dev/null || true

# Minimal /etc files (DNS, passwd, group, nsswitch, CA bundle for opt-in Cloud Transfer Code HTTPS)
cat > "$ROOT/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
EOF
cat > "$ROOT/etc/group" <<'EOF'
root:x:0:
EOF
cat > "$ROOT/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
hosts: files dns
EOF
mkdir -p "$ROOT/etc/ssl/certs"
if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    cp -L /etc/ssl/certs/ca-certificates.crt "$ROOT/etc/ssl/certs/ca-certificates.crt"
fi

# Copy custom undervolty_smu.ko + targeted AM5/USB/NIC kernel modules & their exact dependencies!
# Deliberately EXCLUDES nvme.ko so Windows NVMe SSDs cannot be attached!
cp -a "$WORK_DIR/kmod/undervolty_smu.ko" "$ROOT/lib/modules/$KVER/extra/undervolty_smu.ko"
cp -a "/lib/modules/$KVER/modules.order" "/lib/modules/$KVER/modules.builtin" \
      "/lib/modules/$KVER/modules.builtin.modinfo" "$ROOT/lib/modules/$KVER/" 2>/dev/null || true

copy_mod_with_deps() {
    local mod="$1"
    modprobe -S "$KVER" --show-depends "$mod" 2>/dev/null | awk '$1=="insmod"{print $2}' | while read -r mpath; do
        [[ -f "$mpath" ]] || continue
        case "$mpath" in
            */nvme*) continue ;; # Never copy nvme modules
        esac
        local rel="${mpath#/lib/modules/$KVER/}"
        mkdir -p "$ROOT/lib/modules/$KVER/$(dirname "$rel")"
        cp -n "$mpath" "$ROOT/lib/modules/$KVER/$rel" 2>/dev/null || true
    done
}

log "Copying targeted AM5, USB HID keyboard, storage, FAT, DRM/TTM, Watchdog & NIC/Wi-Fi kernel modules (excluding NVMe)..."
for m in usbhid hid-generic hid-apple hid-logitech-dj hid-logitech-hidpp \
         scsi_mod sd_mod usb-common usbcore xhci-hcd xhci-pci ehci-hcd ehci-pci \
         usb-storage uas virtio virtio_ring virtio_pci virtio_blk virtio_scsi \
         fat vfat nls_cp437 nls_iso8859-1 nls_utf8 exfat \
         msr cpuid k10temp amd_3d_vcache sp5100_tco \
         video wmi ttm drm_ttm_helper i2c-algo-bit cec ecdsa_generic \
         virtio_net e1000 e1000e igc realtek r8169 atlantic r8152 \
         iwlwifi iwlmvm mt7921e mt7925e ath11k_pci ath12k rtw89_8852ce; do
    copy_mod_with_deps "$m"
done
# Decompress .ko.zst modules to raw .ko so the single solid zstd initramfs compresses better
# and modprobe/insmod never fails due to double-compression or kernel decompress config.
find "$ROOT/lib/modules/$KVER" -name '*.ko.zst' -exec zstd -d -q --rm {} +

depmod -b "$ROOT" "$KVER"
# Ubuntu 24.04 kmod searches /usr/lib/modules/<kver> by default (usr-merged)
mkdir -p "$ROOT/usr/lib"
ln -sfn /lib/modules "$ROOT/usr/lib/modules"

# Always include tiny regulatory DB & Realtek NIC firmware if present on host
mkdir -p "$ROOT/lib/firmware"
for fw in /lib/firmware/regulatory.db /lib/firmware/regulatory.db.p7s; do
    [[ -f "$fw" ]] && cp -a "$fw" "$ROOT/lib/firmware/" || true
done
if [[ -d /lib/firmware/rtl_nic ]]; then
    mkdir -p "$ROOT/lib/firmware/rtl_nic"
    cp -a /lib/firmware/rtl_nic/rtl8125* /lib/firmware/rtl_nic/rtl8126* /lib/firmware/rtl_nic/rtl8168* "$ROOT/lib/firmware/rtl_nic/" 2>/dev/null || true
fi

# Optional targeted AM5 Wi-Fi 6E/7 firmware blobs (only when --include-wifi-firmware is passed)
if [[ "$INCLUDE_WIFI_FW" == "1" ]]; then
    log "Staging targeted AM5 Wi-Fi 6E/7 firmware blobs from /lib/firmware..."
    mkdir -p "$ROOT/lib/firmware/mediatek" "$ROOT/lib/firmware/ath12k" "$ROOT/lib/firmware/ath11k" "$ROOT/lib/firmware/rtw89"
    cp -a /lib/firmware/mediatek/mt7925* /lib/firmware/mediatek/WIFI_*MT7922* /lib/firmware/mediatek/WIFI_*MT7961* "$ROOT/lib/firmware/mediatek/" 2>/dev/null || true
    cp -a /lib/firmware/iwlwifi-ty-* /lib/firmware/iwlwifi-ma-* /lib/firmware/iwlwifi-so-* /lib/firmware/iwlwifi-gl-* "$ROOT/lib/firmware/" 2>/dev/null || true
    cp -a /lib/firmware/ath12k/WCN7850 "$ROOT/lib/firmware/ath12k/" 2>/dev/null || true
    cp -a /lib/firmware/ath11k/WCN6855 "$ROOT/lib/firmware/ath11k/" 2>/dev/null || true
    cp -a /lib/firmware/rtw89/rtw8852c* "$ROOT/lib/firmware/rtw89/" 2>/dev/null || true
fi

# Optional local stressers staging (y-cruncher / mprime binaries provided by user)
if [[ -n "$STRESSERS_DIR" && -d "$STRESSERS_DIR" ]]; then
    log "Bundling local stressers from $STRESSERS_DIR..."
    cp -a "$STRESSERS_DIR/"* "$ROOT/opt/undervolty/stressers/" 2>/dev/null || true
fi

# Optional native Linux y-cruncher & mprime bundler
if [[ "$BUNDLE_STRESSERS" == "1" ]]; then
    mkdir -p "$WORK_DIR/dl"
    log "Attempting optional download of native Linux mprime..."
    if curl -fsSL --max-time 60 "https://www.mersenne.org/download/software/v30/30.19/p95v3019b20.linux64.tar.gz" -o "$WORK_DIR/dl/mprime.tar.gz"; then
        mkdir -p "$ROOT/opt/undervolty/stressers/mprime"
        tar -xzf "$WORK_DIR/dl/mprime.tar.gz" -C "$ROOT/opt/undervolty/stressers/mprime" mprime 2>/dev/null || true
        chmod +x "$ROOT/opt/undervolty/stressers/mprime/mprime" 2>/dev/null || true
    else
        log "WARN: Could not download mprime; users can also place Linux y-cruncher/mprime in UVDATA/undervolty/tools/."
    fi

    log "Attempting optional download of native Linux static y-cruncher..."
    if curl -fsSL --max-time 90 "https://www.numberworld.org/y-cruncher/y-cruncher%20v0.8.7.9547-static.tar.xz" -o "$WORK_DIR/dl/y-cruncher.tar.xz"; then
        mkdir -p "$ROOT/opt/undervolty/stressers/y-cruncher"
        if tar -xJf "$WORK_DIR/dl/y-cruncher.tar.xz" -C "$ROOT/opt/undervolty/stressers/y-cruncher" 2>/dev/null; then
            # Prune non-AM5 CPU arch binaries (Intel/pre-Zen2) and Custom Formulas to save ~125 MB in RAM initramfs
            find "$ROOT/opt/undervolty/stressers/y-cruncher" -type d -name 'Custom Formulas' -exec rm -rf {} + 2>/dev/null || true
            find "$ROOT/opt/undervolty/stressers/y-cruncher" -maxdepth 3 -path '*/Binaries/*' -type f \
                ! -name 'Tuning.txt' ! -name 'Libraries.txt' \
                ! -name '*ZN5*' ! -name '*ZN4*' ! -name '*ZN2*' -delete 2>/dev/null || true
            find "$ROOT/opt/undervolty/stressers/y-cruncher" -type f \( -name 'y-cruncher' -o -path '*/Binaries/*' \) -exec chmod +x {} + 2>/dev/null || true
        else
            log "WARN: Could not extract y-cruncher archive (ensure xz-utils is installed); users can place Linux y-cruncher in UVDATA/undervolty/tools/."
        fi
    else
        log "WARN: Could not download y-cruncher; users can also place Linux y-cruncher/mprime in UVDATA/undervolty/tools/."
    fi
fi

# Harvest shared library dependencies for any dynamically linked bundled stressers (e.g., mprime -> libgmp/libstdc++)
if [[ -d "$ROOT/opt/undervolty/stressers" ]]; then
    find "$ROOT/opt/undervolty/stressers" -type f -executable | while read -r sbin; do
        (ldd "$sbin" 2>/dev/null || true) | awk '/=> \//{print $3} /^[[:space:]]*\//{print $1}' | sort -u | while read -r lib; do
            [[ -f "$lib" ]] || continue
            mkdir -p "$ROOT$(dirname "$lib")"
            cp -nL "$lib" "$ROOT$lib" 2>/dev/null || true
        done
    done
fi

# Pack zstd-compressed RAM initramfs
log "Packing zstd RAM-resident initramfs..."
(cd "$ROOT" && find . -print0 | cpio --null -ov --format=newc 2>/dev/null | zstd -T0 -12 -q -o "$WORK_DIR/iso/boot/initramfs.img")
cp -L "/boot/vmlinuz-$KVER" "$WORK_DIR/iso/boot/vmlinuz"
echo "undervolty-usb-v1" > "$WORK_DIR/iso/boot/.undervolty-usb-boot"

INITRD_MB=$(du -m "$WORK_DIR/iso/boot/initramfs.img" | awk '{print $1}')
VMLINUZ_MB=$(du -m "$WORK_DIR/iso/boot/vmlinuz" | awk '{print $1}')
log "Kernel: ${VMLINUZ_MB} MB | RAM initramfs: ${INITRD_MB} MB"

# 4. Write GRUB boot configuration (UEFI + Legacy BIOS + standalone USB)
# Uses unique /boot/.undervolty-usb-boot marker so multi-boot Linux SSDs are NEVER matched by mistake!
cat > "$WORK_DIR/iso/boot/grub/grub.cfg" <<'EOF'
set timeout=4
set default=0
search --no-floppy --file --set=root /boot/.undervolty-usb-boot

menuentry "Undervolty USB — AM5 Layer-0 Tuning Appliance (Full +200 MHz PBO, RAM-Boot)" {
    linux /boot/vmlinuz amd_pstate=active modprobe.blacklist=nvme irqaffinity=0 nohz_full=1-N rcu_nocbs=1-N quiet loglevel=3
    initrd /boot/initramfs.img
}

menuentry "Undervolty USB — Safe Verbose Mode (No Tickless Isolation, Full Console Logs)" {
    linux /boot/vmlinuz amd_pstate=active modprobe.blacklist=nvme loglevel=6
    initrd /boot/initramfs.img
}

menuentry "Undervolty USB — Serial Console + QEMU Simulation Self-Test" {
    linux /boot/vmlinuz console=tty0 console=ttyS0,115200n8 panic=1 modprobe.blacklist=nvme irqaffinity=0 nohz_full=1-N rcu_nocbs=1-N undervolty.sim=1 undervolty.autotest=1
    initrd /boot/initramfs.img
}

menuentry "Reboot into UEFI Firmware Setup (BIOS)" {
    fwsetup
}
EOF

# Tiny stub embedded in BOOTX64.EFI so UVBOOT:/boot/grub/grub.cfg is loaded dynamically and editable!
# IMPORTANT: Do NOT override 'prefix' here — keep prefix=(memdisk)/boot/grub so GRUB always resolves
# any embedded x86_64-efi/*.mod directly from BOOTX64.EFI even when UVBOOT only holds grub.cfg.
cat > "$WORK_DIR/efi_stub.cfg" <<'EOF'
search --no-floppy --file --set=root /boot/.undervolty-usb-boot
if [ -f ($root)/boot/grub/grub.cfg ]; then
    configfile ($root)/boot/grub/grub.cfg
fi
EOF

# Common cross-platform modules for Hybrid BIOS+UEFI ISO (grub-mkrescue also installs efi_gop/efifwsetup
# under /boot/grub/x86_64-efi/), plus UEFI-only modules preloaded directly into standalone BOOTX64.EFI.
# --disable-shim-lock prevents GRUB 2.12 from rejecting unsigned kernels with "shim_lock protocol not found."
GRUB_COMMON_MODS="part_gpt part_msdos fat exfat iso9660 normal linux boot gzio xzio bufio search search_fs_file search_label configfile echo test all_video gfxterm serial terminal reboot halt sleep"
GRUB_EFI_MODS="$GRUB_COMMON_MODS efi_gop efifwsetup"

# 5. Build Hybrid UEFI + Legacy BIOS Bootable ISO
ISO_PATH="$OUT_DIR/undervolty-usb-x86_64.iso"
log "Building Hybrid UEFI+BIOS bootable ISO: $ISO_PATH..."
grub-mkrescue --disable-shim-lock \
    --modules="$GRUB_COMMON_MODS" \
    -o "$ISO_PATH" "$WORK_DIR/iso" \
    -- -volid "UNDERVOLTY_USB" >/dev/null 2>&1

# Also export standalone EFI boot files + kernel/initrd manifest for Windows 1-click USB creator
STAGE_USB="$OUT_DIR/usb-boot-files"
rm -rf "$STAGE_USB"
mkdir -p "$STAGE_USB/EFI/BOOT" "$STAGE_USB/boot/grub"
grub-mkstandalone -O x86_64-efi \
    --disable-shim-lock \
    -o "$STAGE_USB/EFI/BOOT/BOOTX64.EFI" \
    --modules="$GRUB_EFI_MODS" \
    "boot/grub/grub.cfg=$WORK_DIR/efi_stub.cfg"
cp -a "$WORK_DIR/iso/boot/vmlinuz" "$STAGE_USB/boot/vmlinuz"
cp -a "$WORK_DIR/iso/boot/initramfs.img" "$STAGE_USB/boot/initramfs.img"
cp -a "$WORK_DIR/iso/boot/.undervolty-usb-boot" "$STAGE_USB/boot/.undervolty-usb-boot"
cp -a "$WORK_DIR/iso/boot/grub/grub.cfg" "$STAGE_USB/boot/grub/grub.cfg"
cp -a "$WORK_DIR/kmod/undervolty_smu.ko" "$OUT_DIR/undervolty_smu.ko"
cp -a "$WORK_DIR/tools/uv-hwctl" "$OUT_DIR/uv-hwctl"
cp -a "$WORK_DIR/tools/uv-gpustress" "$OUT_DIR/uv-gpustress"

# 5b. Optional Sidecar RAM-Loadable Linux GPU Runtime Pack (gpu-runtime.sqfs for UVDATA)
# Keeps UVBOOT lean (<80 MB, fits 256 MB ESP) while giving full bare-metal RTX 50/40/30 NVML + CUDA PTX + Tensor + Vulkan 3D + RT!
GPU_SQFS_BUILT=0
if [[ "$INCLUDE_GPU_RUNTIME" == "1" ]]; then
    if ! command -v mksquashfs >/dev/null 2>&1; then
        echo "ERROR: --include-gpu-runtime requires mksquashfs (install squashfs-tools)." >&2
        exit 1
    fi
    if [[ -z "$NVIDIA_BRANCH" ]]; then
        for cand_b in 595 590 580 575 570; do
            if apt-cache show "linux-modules-nvidia-${cand_b}-open-${KVER}" >/dev/null 2>&1; then
                NVIDIA_BRANCH="$cand_b"
                break
            fi
        done
    fi
    if [[ -z "$NVIDIA_BRANCH" ]]; then
        echo "ERROR: No prebuilt linux-modules-nvidia-*-open-${KVER} package found in apt cache (run apt-get update)." >&2
        exit 1
    fi

    log "Building RAM-loadable Linux GPU Runtime Pack (nvidia-${NVIDIA_BRANCH}-open for ${KVER})..."
    GPU_DL="$WORK_DIR/gpu-debs"
    GPU_EX="$WORK_DIR/gpu-extract"
    GPU_RT="$WORK_DIR/gpu-runtime-root"
    mkdir -p "$GPU_DL" "$GPU_EX" \
        "$GPU_RT/lib/modules/$KVER/nvidia-open" \
        "$GPU_RT/lib/firmware/nvidia" \
        "$GPU_RT/lib/x86_64-linux-gnu" \
        "$GPU_RT/share/vulkan/icd.d"

    (cd "$GPU_DL" && apt-get download -qq \
        "linux-modules-nvidia-${NVIDIA_BRANCH}-open-${KVER}" \
        "libnvidia-compute-${NVIDIA_BRANCH}" \
        "libnvidia-gl-${NVIDIA_BRANCH}")
    dpkg-deb -x "$GPU_DL/linux-modules-nvidia-${NVIDIA_BRANCH}-open-${KVER}"_*.deb "$GPU_EX"
    dpkg-deb -x "$GPU_DL/libnvidia-compute-${NVIDIA_BRANCH}"_*.deb "$GPU_EX"
    dpkg-deb -x "$GPU_DL/libnvidia-gl-${NVIDIA_BRANCH}"_*.deb "$GPU_EX"

    NV_KO_PATH="$(find "$GPU_EX/lib/modules/$KVER" -name 'nvidia.ko' -print -quit)"
    NV_MOD_DIR="$(dirname "$NV_KO_PATH")"
    NV_VER="$(modinfo -F version "$NV_KO_PATH" 2>/dev/null | tr -d '\r\n')"
    if [[ -z "$NV_VER" ]]; then
        echo "ERROR: Could not determine nvidia.ko driver version." >&2
        exit 1
    fi
    log "  NVIDIA open kernel module version: $NV_VER"

    # Download exact matching GSP firmware package
    (cd "$GPU_DL" && apt-get download -qq "nvidia-firmware-${NVIDIA_BRANCH}-${NV_VER}")
    dpkg-deb -x "$GPU_DL/nvidia-firmware-${NVIDIA_BRANCH}-${NV_VER}"_*.deb "$GPU_EX"

    for kmod_name in nvidia.ko nvidia-uvm.ko nvidia-modeset.ko nvidia-drm.ko; do
        [[ -f "$NV_MOD_DIR/$kmod_name" ]] && cp -a "$NV_MOD_DIR/$kmod_name" "$GPU_RT/lib/modules/$KVER/nvidia-open/"
    done
    if [[ -d "$GPU_EX/lib/firmware/nvidia/$NV_VER" ]]; then
        mkdir -p "$GPU_RT/lib/firmware/nvidia/$NV_VER"
        cp -a "$GPU_EX/lib/firmware/nvidia/$NV_VER/"*.bin "$GPU_RT/lib/firmware/nvidia/$NV_VER/" 2>/dev/null || true
    fi

    # Copy exact NVML + CUDA PTX JIT + Vulkan ICD + RT Core shared libraries
    EX_LIB="$GPU_EX/usr/lib/x86_64-linux-gnu"
    RT_LIB="$GPU_RT/lib/x86_64-linux-gnu"
    for pat in \
        "libnvidia-ml.so.*" "libcuda.so.*" "libnvidia-ptxjitcompiler.so.*" "libnvidia-gpucomp.so.*" \
        "libGLX_nvidia.so.*" "libnvidia-glcore.so.*" "libnvidia-rtcore.so.*" "libnvidia-glvkspirv.so.*" \
        "libnvidia-glsi.so.*" "libnvidia-tls.so.*" "libnvidia-cbl.so.*"; do
        cp -a "$EX_LIB/"$pat "$RT_LIB/" 2>/dev/null || true
    done
    ln -sfn "libnvidia-ml.so.${NV_VER}" "$RT_LIB/libnvidia-ml.so.1"
    ln -sfn "libcuda.so.${NV_VER}" "$RT_LIB/libcuda.so.1"
    ln -sfn "libnvidia-ptxjitcompiler.so.${NV_VER}" "$RT_LIB/libnvidia-ptxjitcompiler.so.1"
    ln -sfn "libGLX_nvidia.so.${NV_VER}" "$RT_LIB/libGLX_nvidia.so.0"

    # Stage minimal Vulkan loader + X11/XCB/DRM client libs needed by libGLX_nvidia.so.0 (including all dlopen'd XCB libs)
    GPU_CLIENT_LIBS=(
        "libvulkan.so.1:libvulkan1"
        "libdrm.so.2:libdrm2"
        "libX11.so.6:libx11-6"
        "libX11-xcb.so.1:libx11-xcb1"
        "libXext.so.6:libxext6"
        "libxcb.so.1:libxcb1"
        "libxcb-dri3.so.0:libxcb-dri3-0"
        "libxcb-present.so.0:libxcb-present0"
        "libxcb-glx.so.0:libxcb-glx0"
        "libxcb-randr.so.0:libxcb-randr0"
        "libxcb-sync.so.1:libxcb-sync1"
        "libxcb-xfixes.so.0:libxcb-xfixes0"
        "libXau.so.6:libxau6"
        "libXdmcp.so.6:libxdmcp6"
        "libbsd.so.0:libbsd0"
        "libmd.so.0:libmd0"
    )
    for cand_gcc in "/usr/lib/x86_64-linux-gnu/libgcc_s.so.1" "/lib/x86_64-linux-gnu/libgcc_s.so.1"; do
        if [[ -e "$cand_gcc" ]]; then
            cp -L "$cand_gcc" "$RT_LIB/libgcc_s.so.1" 2>/dev/null || true
            break
        fi
    done
    MISSING_GPU_PKGS=()
    for pair in "${GPU_CLIENT_LIBS[@]}"; do
        syslib="${pair%%:*}"
        debpkg="${pair#*:}"
        for cand_l in "/usr/lib/x86_64-linux-gnu/$syslib" "/lib/x86_64-linux-gnu/$syslib"; do
            if [[ -e "$cand_l" ]]; then
                cp -L "$cand_l" "$RT_LIB/$syslib" 2>/dev/null || true
                break
            fi
        done
        if [[ ! -f "$RT_LIB/$syslib" ]]; then
            MISSING_GPU_PKGS+=("$debpkg")
        fi
    done
    if [[ "${#MISSING_GPU_PKGS[@]}" -gt 0 ]]; then
        GPU_CLIENT_DL="$GPU_DL/client-debs"
        mkdir -p "$GPU_CLIENT_DL"
        (cd "$GPU_CLIENT_DL" && apt-get download -qq "${MISSING_GPU_PKGS[@]}")
        for xdeb in "$GPU_CLIENT_DL"/*.deb; do
            [[ -f "$xdeb" ]] && dpkg-deb -x "$xdeb" "$GPU_EX"
        done
        for pair in "${GPU_CLIENT_LIBS[@]}"; do
            syslib="${pair%%:*}"
            [[ -f "$RT_LIB/$syslib" ]] && continue
            for cand_l in "$GPU_EX/usr/lib/x86_64-linux-gnu/$syslib" "$GPU_EX/lib/x86_64-linux-gnu/$syslib"; do
                if [[ -e "$cand_l" ]]; then
                    cp -L "$cand_l" "$RT_LIB/$syslib" 2>/dev/null || true
                    break
                fi
            done
        done
    fi

    # Verify all required NVIDIA/Vulkan/X11/XCB/DRM libs are staged and have ZERO unresolved DT_NEEDED entries
    if ! command -v readelf >/dev/null 2>&1; then
        echo "ERROR: readelf (binutils) is required to audit gpu-runtime.sqfs shared libraries." >&2
        exit 1
    fi
    for req_so in libnvidia-ml.so.1 libcuda.so.1 libnvidia-ptxjitcompiler.so.1 libGLX_nvidia.so.0 \
                  libvulkan.so.1 libdrm.so.2 libX11.so.6 libX11-xcb.so.1 libXext.so.6 \
                  libxcb.so.1 libxcb-dri3.so.0 libxcb-present.so.0 \
                  libxcb-glx.so.0 libxcb-randr.so.0 libxcb-sync.so.1 libxcb-xfixes.so.0; do
        if [[ ! -e "$RT_LIB/$req_so" ]]; then
            echo "ERROR: gpu-runtime.sqfs missing required shared library: $req_so" >&2
            exit 1
        fi
    done
    MISSING_NEEDED=0
    CHECKED_ELFS=0
    CHECKED_NEEDED=0
    for elf_so in "$RT_LIB"/*.so*; do
        [[ -f "$elf_so" && ! -L "$elf_so" ]] || continue
        CHECKED_ELFS=$((CHECKED_ELFS + 1))
        while IFS= read -r need_lib; do
            [[ -z "$need_lib" ]] && continue
            CHECKED_NEEDED=$((CHECKED_NEEDED + 1))
            found_lib=0
            for search_d in "$RT_LIB" "$ROOT/lib/x86_64-linux-gnu" "$ROOT/usr/lib/x86_64-linux-gnu" "$ROOT/lib64"; do
                if [[ -e "$search_d/$need_lib" ]]; then
                    found_lib=1
                    break
                fi
            done
            if [[ "$found_lib" == "0" ]]; then
                echo "ERROR: Unresolved DT_NEEDED in gpu-runtime.sqfs: $(basename "$elf_so") -> $need_lib" >&2
                MISSING_NEEDED=1
            fi
        done < <(readelf -d "$elf_so" 2>/dev/null | awk -F'[][]' '/NEEDED/{print $2}')
    done
    if [[ "$CHECKED_ELFS" -lt 10 || "$CHECKED_NEEDED" -lt 20 || "$MISSING_NEEDED" != "0" ]]; then
        echo "ERROR: gpu-runtime.sqfs DT_NEEDED audit failed (elfs=$CHECKED_ELFS needed=$CHECKED_NEEDED missing=$MISSING_NEEDED)." >&2
        exit 1
    fi
    log "  Verified gpu-runtime.sqfs shared libraries ($CHECKED_ELFS ELFs, $CHECKED_NEEDED DT_NEEDED entries, 0 unresolved)"

    VK_API_VER="1.4.329"
    if [[ -f "$GPU_EX/usr/share/vulkan/icd.d/nvidia_icd.json" ]]; then
        PARSED_VK_VER="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["ICD"].get("api_version",""))' "$GPU_EX/usr/share/vulkan/icd.d/nvidia_icd.json" 2>/dev/null || true)"
        [[ -n "$PARSED_VK_VER" ]] && VK_API_VER="$PARSED_VK_VER"
    fi
    cat > "$GPU_RT/share/vulkan/icd.d/nvidia_icd.json" <<EOF
{
    "file_format_version" : "1.0.1",
    "ICD": {
        "library_path": "/opt/undervolty/gpu-runtime/lib/x86_64-linux-gnu/libGLX_nvidia.so.0",
        "api_version" : "$VK_API_VER"
    }
}
EOF

    # Runtime dynamic-loader shift-left gate: verify libGLX_nvidia.so.0 + uv-gpustress --probe
    # resolve EVERY dlopen()'d library strictly from $RT_LIB or $ROOT (zero fallback to host /lib or /usr/lib!)
    if [[ -x "$ROOT/lib64/ld-linux-x86-64.so.2" && -x "$ROOT/usr/local/bin/uv-gpustress" ]]; then
        TEST_ICD="$WORK_DIR/nvidia_icd_audit.json"
        sed "s|/opt/undervolty/gpu-runtime|$GPU_RT|g" "$GPU_RT/share/vulkan/icd.d/nvidia_icd.json" > "$TEST_ICD"
        AUDIT_LD_PATH="$RT_LIB:$ROOT/lib/x86_64-linux-gnu:$ROOT/usr/lib/x86_64-linux-gnu:$ROOT/lib64"
        AUDIT_OUT="$(LD_DEBUG=libs VK_LOADER_LAYERS_DISABLE='~implicit~' \
            VK_DRIVER_FILES="$TEST_ICD" VK_ICD_FILENAMES="$TEST_ICD" \
            "$ROOT/lib64/ld-linux-x86-64.so.2" --inhibit-cache --library-path "$AUDIT_LD_PATH" \
            "$ROOT/usr/local/bin/uv-gpustress" --probe 2>&1 || true)"
        HOST_LEAKS="$(printf '%s\n' "$AUDIT_OUT" | awk '/calling init:/{print $NF}' | grep -v "^$RT_LIB/" | grep -v "^$ROOT/" || true)"
        if [[ -n "$HOST_LEAKS" ]]; then
            echo "ERROR: Runtime dlopen host-library leak detected during uv-gpustress --probe:" >&2
            printf '%s\n' "$HOST_LEAKS" >&2
            exit 1
        fi
        if ! printf '%s\n' "$AUDIT_OUT" | grep -q "calling init: $RT_LIB/libGLX_nvidia.so.0"; then
            echo "ERROR: Runtime audit failed to load $RT_LIB/libGLX_nvidia.so.0 via libvulkan.so.1!" >&2
            exit 1
        fi
        log "  Verified runtime LD_DEBUG=libs dlopen isolation (0 host-library leaks for libGLX_nvidia.so.0 + uv-gpustress)"
    fi
    cat > "$GPU_RT/manifest.json" <<EOF
{
  "schemaVersion": 1,
  "kver": "$KVER",
  "nvidiaBranch": "$NVIDIA_BRANCH",
  "nvidiaDriverVersion": "$NV_VER",
  "builtUtc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "components": ["nvidia-open-kmod", "gsp-firmware", "nvml", "cuda-ptx-tensor", "vulkan-3d-rt"]
}
EOF

    mksquashfs "$GPU_RT" "$OUT_DIR/gpu-runtime.sqfs" -comp zstd -Xcompression-level 12 -noappend -quiet
    SQFS_MB=$(du -m "$OUT_DIR/gpu-runtime.sqfs" | awk '{print $1}')
    log "Built RAM-loadable GPU Runtime Pack: $OUT_DIR/gpu-runtime.sqfs (${SQFS_MB} MB)"
    GPU_SQFS_BUILT=1
fi

# 6. Build Dual-Partition Raw UEFI USB Image (Partition 1: UVBOOT FAT32 EFI, Partition 2: UVDATA writable FAT32!)
if [[ "$BUILD_IMG" == "1" ]]; then
    IMG_PATH="$OUT_DIR/undervolty-usb-x86_64.img"
    log "Building Dual-Partition UEFI USB Disk Image (UVBOOT + writable UVDATA): $IMG_PATH..."
    # Calculate size cleanly: boot payload + 64 MB headroom for UVBOOT + 64 MB writable UVDATA
    BOOT_MB=$(( VMLINUZ_MB + INITRD_MB + 48 ))
    if [[ "$BOOT_MB" -lt 128 ]]; then BOOT_MB=128; fi
    DATA_MB=64
    TOTAL_MB=$(( BOOT_MB + DATA_MB + 8 ))

    rm -f "$IMG_PATH"
    truncate -s "${TOTAL_MB}M" "$IMG_PATH"
    parted -s "$IMG_PATH" mklabel gpt
    parted -s "$IMG_PATH" mkpart UVBOOT fat32 1MiB "${BOOT_MB}MiB"
    parted -s "$IMG_PATH" set 1 esp on
    parted -s "$IMG_PATH" mkpart UVDATA fat32 "${BOOT_MB}MiB" "$((BOOT_MB + DATA_MB))MiB"

    # Build both FAT32 partition images in userspace (no loop device required inside WSL2!)
    P1_IMG="$WORK_DIR/p1_boot.fat"
    P2_IMG="$WORK_DIR/p2_data.fat"
    truncate -s "$((BOOT_MB - 1))M" "$P1_IMG"
    truncate -s "${DATA_MB}M" "$P2_IMG"
    mkfs.fat -F 32 -n "UVBOOT" "$P1_IMG" >/dev/null
    mkfs.fat -F 32 -n "UVDATA" "$P2_IMG" >/dev/null

    mmd -i "$P1_IMG" ::/EFI ::/EFI/BOOT ::/boot ::/boot/grub
    mcopy -i "$P1_IMG" "$STAGE_USB/EFI/BOOT/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI
    mcopy -i "$P1_IMG" "$STAGE_USB/boot/vmlinuz" ::/boot/vmlinuz
    mcopy -i "$P1_IMG" "$STAGE_USB/boot/initramfs.img" ::/boot/initramfs.img
    mcopy -i "$P1_IMG" "$STAGE_USB/boot/.undervolty-usb-boot" ::/boot/.undervolty-usb-boot
    mcopy -i "$P1_IMG" "$STAGE_USB/boot/grub/grub.cfg" ::/boot/grub/grub.cfg

    mmd -i "$P2_IMG" ::/undervolty ::/undervolty/state ::/undervolty/profiles ::/undervolty/exports ::/undervolty/reports ::/undervolty/logs ::/undervolty/tools ::/undervolty/firmware
    cat > "$WORK_DIR/wifi.conf.example" <<'EOF'
# Optional pre-seeded Wi-Fi credentials for Undervolty USB
# Rename this file to wifi.conf on the UVDATA partition before booting.
SSID=YourWiFiNetworkName
PSK=YourWiFiPassword
EOF
    mcopy -i "$P2_IMG" "$WORK_DIR/wifi.conf.example" ::/undervolty/wifi.conf.example

    # Embed partitions directly at exact MiB offsets
    dd if="$P1_IMG" of="$IMG_PATH" bs=1M seek=1 conv=notrunc status=none
    dd if="$P2_IMG" of="$IMG_PATH" bs=1M seek="$BOOT_MB" conv=notrunc status=none
fi

(cd "$OUT_DIR" && sha256sum undervolty-usb-x86_64.iso $( [[ "$BUILD_IMG" == "1" ]] && echo undervolty-usb-x86_64.img ) $( [[ "$GPU_SQFS_BUILT" == "1" ]] && echo gpu-runtime.sqfs ) > SHA256SUMS.txt)
log "DONE! Build artifacts in $OUT_DIR:"
ls -lh "$OUT_DIR"/undervolty-usb-x86_64.* "$OUT_DIR"/SHA256SUMS.txt $( [[ "$GPU_SQFS_BUILT" == "1" ]] && echo "$OUT_DIR/gpu-runtime.sqfs" )
