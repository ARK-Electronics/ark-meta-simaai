#!/bin/bash
# Runs on the Modalix as root. Installs the carrier overlay into both eLxr boot
# slots and points U-Boot at it. USB/HDMI helpers apply userspace bits that the
# overlay does not cover.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
source "$HERE/overlay.conf"

DTBO="$HERE/${OVERLAY_NAME}.dtbo"
if [ ! -f "$DTBO" ]; then
    echo "ERROR: missing $DTBO" >&2
    exit 1
fi

# Stock eLxr carries no carrier identity, so a previous stamp is the only thing that can
# tell us the SoM moved carriers. Not fatal: SoMs get swapped between carriers on the bench.
if [ -f /etc/ark_modalix ]; then
    previous=$(sed -n 's/^product=//p' /etc/ark_modalix)
    if [ -n "$previous" ] && [ "$previous" != "$PRODUCT" ]; then
        echo "NOTE: replacing the $previous overlay with $PRODUCT"
    fi
fi

install_tree() {
    local dest="$1"
    mkdir -p "$dest/overlays"
    install -m 0644 "$DTBO" "$dest/${OVERLAY_NAME}.dtbo"
    cp -f "$dest/${OVERLAY_NAME}.dtbo" "$dest/overlays/"
}

# Point U-Boot's boot.scr at this overlay when dtbos is empty. The No-UART1
# eLxr image keeps its environment in the U-Boot binary (CONFIG_ENV_IS_NOWHERE)
# and selects fdt_name from the SoM id, so fw_setenv does not affect the next boot.
patch_bootscript() {
    local img="$1"
    local name="${OVERLAY_NAME}.dtbo"
    [ -f "$img" ] || return 0
    python3 - "$img" "$name" << 'PY'
import os, pathlib, re, struct, sys, time, zlib
img = pathlib.Path(sys.argv[1])
name = sys.argv[2]
data = img.read_bytes()
payload = data[64:]
text = payload[8:] if len(payload) > 8 and payload[8:9] == b"#" else payload
text = text.split(b"\x00", 1)[0].decode()
original = text
needle = "setenv all_dtbos\n"
insert = 'if test -z "${dtbos}"; then setenv dtbos %s; fi\n' % name
if needle not in text:
    raise SystemExit("no dtbo hook in %s" % img)
# Drop a previous carrier's line. The first one to run wins, so a stale line
# left ahead of ours would keep the old overlay after a carrier swap.
text = re.sub(r'(?m)^if test -z "\$\{dtbos\}"; then setenv dtbos [^;\n]*; fi\n', "", text)
text = text.replace(needle, insert + needle, 1)
# A failed `fdt apply` aborts the sourced script before booti. Keep booting.
apply = "fdt apply ${dtbo_addr}\n"
guarded = "if fdt apply ${dtbo_addr}; then echo applied ${dtbo}; else echo OVERLAY ${dtbo} failed; fi\n"
if apply in text and "OVERLAY ${dtbo} failed" not in text:
    text = text.replace(apply, guarded, 1)
# Four IMX219 nodes need more room than the stock 64 KiB fdt resize.
resize = "fdt resize ${dtb_resize}\n"
if resize in text:
    text = text.replace(resize, "fdt resize 0x40000\n", 1)
if text == original:
    print("boot script already requests %s" % name)
    raise SystemExit(0)
script = text.encode()
body = struct.pack(">II", len(script), 0) + script
stamp = int(time.time())
dcrc = zlib.crc32(body) & 0xFFFFFFFF
title = b"boot.scr".ljust(32, b"\x00")

def header(hcrc):
    hdr = struct.pack(">IIIIIII", 0x27051956, hcrc, stamp, len(body), 0, 0, dcrc)
    return hdr + struct.pack(">BBBB", 5, 2, 6, 0) + title

hcrc = zlib.crc32(header(0)) & 0xFFFFFFFF
out = header(hcrc) + body
bak = pathlib.Path(str(img) + ".bak")
if not bak.exists():
    bak.write_bytes(data)
# This is the script the slot boots from: never leave it half written.
tmp = pathlib.Path(str(img) + ".tmp")
with open(tmp, "wb") as f:
    f.write(out)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, img)
dfd = os.open(str(img.parent), os.O_RDONLY)
try:
    os.fsync(dfd)
finally:
    os.close(dfd)
print("patched %s" % img)
PY
}

# Flat eLxr (one vfat at /boot, boot.scr.uimg at the root) and the older
# boot-0/boot-1 layout. The No-UART1 image has no boot-0 directory.
active=/boot
active_tmp=0
if [ -d /boot/boot-0 ]; then
    install_tree /boot/boot-0
    install_tree /boot/boot-1
else
    # 3.0 U-Boot passes the partition it booted from (boot.A p1 / boot.B p2)
    # as simaai.bootdev=. That slot's boot.scr.uimg is the one to patch,
    # whatever /boot holds. Older flat images pass none: use /boot.
    bootdev=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^simaai\.bootdev=//p' | head -n1)
    peer=/dev/mmcblk0p2
    if [ -n "$bootdev" ]; then
        if [ ! -b "$bootdev" ]; then
            echo "ERROR: simaai.bootdev=$bootdev is not a block device" >&2
            exit 1
        fi
        case "$bootdev" in
            *p1) peer="${bootdev%p1}p2" ;;
            *p2) peer="${bootdev%p2}p1" ;;
            *) peer="" ;;
        esac
        active=$(findmnt -n -o TARGET --source "$bootdev" 2>/dev/null | head -n1 || true)
        if [ -z "$active" ]; then
            active=/boot
            if mountpoint -q /boot; then
                active=/mnt/ark-boot
                mkdir -p "$active"
                active_tmp=1
            fi
            mount "$bootdev" "$active"
        fi
        echo "booted from $bootdev, mounted at $active"
    elif ! mountpoint -q /boot; then
        echo "ERROR: /boot is not mounted and /proc/cmdline names no simaai.bootdev" >&2
        exit 1
    fi
    mount -o remount,rw "$active"
    install_tree "$active"
    # Older flat images: copy the dtbo to the inactive slot too, but do not
    # rewrite its boot script, so that slot stays a stock boot. On 3.0 leave
    # the other slot alone: it is tRoot's fallback, and a dtbo next to an
    # unpatched script does nothing.
    if [ -n "$bootdev" ]; then
        peer=""
    fi
    if [ -n "$peer" ] && blkid -o value -s TYPE "$peer" 2>/dev/null | grep -qx vfat; then
        if ! findmnt -n --source "$peer" >/dev/null; then
            mkdir -p /mnt/boot-b
            mount -o rw "$peer" /mnt/boot-b
            install_tree /mnt/boot-b
            umount /mnt/boot-b
        fi
    fi
    patch_bootscript "$active/boot.scr.uimg"
    # SiMa 3.0 documents dtbos in a persistent env (fw_setenv, /var/uboot). A
    # value there wins over the boot.scr default, so this overlay would not load.
    if command -v fw_printenv >/dev/null 2>&1; then
        envdtbos=$(fw_printenv -n dtbos 2>/dev/null || true)
        case " $envdtbos " in
            "  "|*" ${OVERLAY_NAME}.dtbo "*) ;;
            *)
                echo "WARNING: U-Boot env dtbos='$envdtbos' replaces ${OVERLAY_NAME}.dtbo at boot." >&2
                echo "         Clear it: sudo mount -o remount,rw /var/uboot && sudo fw_setenv dtbos && sudo mount -o remount,ro /var/uboot" >&2
                ;;
        esac
    fi
fi

install -d /usr/local/sbin
if [ "${FUSB301:-0}" = "1" ]; then
    if [ -f "$HERE/ark-jaj-usb-init.sh" ]; then
        install -m 0755 "$HERE/ark-jaj-usb-init.sh" /usr/local/sbin/ark-jaj-usb-init.sh
    fi
    if [ -f "$HERE/ark-jaj-usb.service" ]; then
        install -m 0644 "$HERE/ark-jaj-usb.service" /etc/systemd/system/ark-jaj-usb.service
        if [ "${USB_HOST_POLICY:-0}" = "1" ]; then
            mkdir -p /etc/systemd/system/ark-jaj-usb.service.d
            printf '%s\n' '[Service]' 'Environment=ROLE_POLICY=prefer-host' > /etc/systemd/system/ark-jaj-usb.service.d/pab-v3.conf
        fi
    fi
else
    # No FUSB301 on this carrier. Remove the helper that older packages installed on
    # every carrier, or that another carrier's package left when the SoM moved carriers.
    systemctl disable --now ark-jaj-usb.service 2>/dev/null || true
    rm -f /etc/systemd/system/ark-jaj-usb.service /usr/local/sbin/ark-jaj-usb-init.sh
    rm -rf /etc/systemd/system/ark-jaj-usb.service.d
fi
if [ "${SYS_POWER:-0}" = "1" ] && [ -f "$HERE/ark-jaj-sys-power.py" ]; then
    install -m 0755 "$HERE/ark-jaj-sys-power.py" /usr/local/sbin/ark-jaj-sys-power.py
    install -m 0644 "$HERE/ark-jaj-sys-power.service" /etc/systemd/system/ark-jaj-sys-power.service
fi

command -v i2cget >/dev/null || apt-get install -y i2c-tools >/dev/null 2>&1 || true
systemctl daemon-reload
if [ "${FUSB301:-0}" = "1" ]; then
    systemctl enable ark-jaj-usb.service 2>/dev/null || true
    # Overlay is not live until reboot; FUSB programming can fail on stock DT.
    /usr/local/sbin/ark-jaj-usb-init.sh || true
fi
if [ "${SYS_POWER:-0}" = "1" ]; then
    systemctl enable ark-jaj-sys-power.service
    systemctl restart ark-jaj-sys-power.service || true
fi
if [ -f "$HERE/install-ark-hdmi.sh" ]; then
    bash "$HERE/install-ark-hdmi.sh" "$HERE" || true
fi

# Older slot layout stores U-Boot env in the FAT file. The No-UART1 image does
# not: boot.scr (patched above) is what applies dtbos, and board id picks fdt_name.
if [ -d /boot/boot-0 ]; then
    mkdir -p /tmp/boot
    cp -a /boot/uboot.env /boot/uboot-redund.env /tmp/boot/
    cat > /tmp/fw_env.config << EOF
/tmp/boot/uboot.env 0x0000 0x80000
/tmp/boot/uboot-redund.env 0x0000 0x80000
EOF
    if [ -f /boot/boot-0/modalix-som_16g_nouart1.dtb ]; then
        fw_setenv -c /tmp/fw_env.config fdt_name modalix-som_16g_nouart1.dtb
    elif [ -f /boot/boot-0/modalix-som_16g.dtb ]; then
        fw_setenv -c /tmp/fw_env.config fdt_name modalix-som_16g.dtb
    elif [ -f /boot/boot-0/modalix-som.dtb ]; then
        fw_setenv -c /tmp/fw_env.config fdt_name modalix-som.dtb
    fi
    fw_setenv -c /tmp/fw_env.config dtbos "${OVERLAY_NAME}.dtbo"
    cp -a /tmp/boot/uboot.env /tmp/boot/uboot-redund.env /boot/
    fw_printenv -c /tmp/fw_env.config fdt_name dtbos
    ls -la "/boot/boot-0/${OVERLAY_NAME}.dtbo"
else
    echo "flat boot: ${OVERLAY_NAME}.dtbo via boot.scr, fdt_name left to the SoM id"
    ls -la "$active/${OVERLAY_NAME}.dtbo"
    if [ "$active_tmp" = 1 ]; then
        sync
        umount "$active"
    fi
    # An A/B update (sima-cli update) installs a stock boot partition on the
    # other slot and boots it. Userspace helpers persist in the overlay, the
    # dtbo and boot.scr patch do not.
    echo "NOTE: re-run this install after every sima-cli update"
fi

cat > /etc/ark_modalix << EOF
product=${PRODUCT}
overlay=${OVERLAY_NAME}
model=${EXPECTED_MODEL}
version=${VERSION}
commit=${COMMIT}
EOF

sync
echo INSTALL_OK
