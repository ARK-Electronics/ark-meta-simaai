#!/usr/bin/env bash
# PAB V3: flash SiMa 3.0 to the SoM eMMC without U-Boot TFTP.
#
# Stock U-Boot 2.1.3 gets no DHCP reply through the PAB V3 KSZ8795 switch, so
# flash_netboot.sh cannot netboot it. This script runs the route in
# docs/sima-3.0-migration.md, section 7:
#   1. copy SiMa's netboot fitImage, DTBs and ramdisk to the board's /boot
#      over SSH and check their sha256 there;
#   2. reboot the board, stop U-Boot on the SoM USB-C console, release the
#      switch, load the files with `load mmc` (the ramdisk in 16 MiB pieces,
#      each checked by CRC32) and boot the ramdisk
#      (scripts/pab-v3-uboot-ramdisk.py);
#   3. start sima-cli, where you type `f <ip>`: that programs tRoot and
#      writes the whole eMMC.
#
# Needs:
#   - the board on SiMa 2.1.3 and reachable over SSH at BOARD_IP. On a stock
#     boot (no ARK overlay) release the switch first:
#     BOARD_IP=<ip> ./scripts/pab-v3-firstboot.sh
#   - the SoM USB-C console (FT230X), with no other program (screen,
#     picocom) holding it; sudo, pyserial and sima-cli >= 2.1.21 on the host
#   - sima-cli's netboot cache for VERSION: any
#     `sima-cli bootimg --boardtype modalix --fwtype elxr -v VERSION --netboot`
#     run fills it, then type q.
#
# Usage:
#   BOARD_IP=192.168.7.143 ./scripts/pab-v3-emmc-netboot.sh
#   BOARD_IP=192.168.1.20 VERSION=3.0.1 ./scripts/pab-v3-emmc-netboot.sh  # 3.0.1 netboot: never run
# SSH_PASS is the installed OS's password for SSH_USER (sima/edgeai by
# default), RAMDISK_PASS that of SiMa's ramdisk (edgeai). NETBOOT_DIR overrides
# the cache directory; it must still hold VERSION's eMMC image.
#
# Written from the manual run on 2026-12-04. Tested only against a simulated
# U-Boot console and an SSH container standing in for the board: not yet run
# on a board.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
BOARD_IP="${BOARD_IP:-}"
VERSION="${VERSION:-3.0.0}"
SSH_USER="${SSH_USER:-sima}"
SSH_PASS="${SSH_PASS:-${PASSWORD:-edgeai}}"
RAMDISK_PASS="${RAMDISK_PASS:-edgeai}"
SERIAL="${SERIAL:-}"
NETBOOT_DIR="${NETBOOT_DIR:-}"
SIMA_CLI="${SIMA_CLI:-}"
STAGE="ark-netboot"                 # directory on the board's /boot
GPIO_CMD="$REPO_DIR/recipes-bsp/u-boot/files/gpios-ark-pab-v3.cmd"
CPIO="simaai-image-palette-modalix.cpio.gz"
LOG="${LOG:-/tmp/pab-v3-emmc-netboot-$(date +%Y%m%d-%H%M%S).log}"

die() { echo "ERROR: $*" >&2; exit 1; }
version_ge() { [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

[[ "$BOARD_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "set BOARD_IP to the board's IPv4 address (it must answer SSH)"
version_ge "$VERSION" 3.0.0 || die "VERSION=$VERSION: this route is for SiMa 3.0"
[ -f "$GPIO_CMD" ] || die "missing $GPIO_CMD"
python3 -c 'import serial' 2>/dev/null || die "python3 cannot import serial: pip install pyserial"

# --- sima-cli (same search as flash_netboot.sh) ---
find_sima_cli() {
    local c
    for c in "$HOME/.sima-cli/.venv/bin/sima-cli" "$HOME/.local/bin/sima-cli" \
             "$HOME/.sima-cli/bin/sima-cli" "$(command -v sima-cli || true)"; do
        if [ -n "$c" ] && [ -x "$c" ]; then echo "$c"; return 0; fi
    done
    return 1
}
[ -n "$SIMA_CLI" ] || SIMA_CLI="$(find_sima_cli || true)"
if [ -z "$SIMA_CLI" ] || [ ! -x "$SIMA_CLI" ]; then
    die "sima-cli not found (set SIMA_CLI=/path/to/sima-cli)"
fi
export SIMA_CLI_CHECK_FOR_UPDATE=0
have="$("$SIMA_CLI" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1 || true)"
if [ -z "$have" ] || ! version_ge "$have" 2.1.21; then
    die "sima-cli ${have:-unknown} is older than 2.1.21, which SiMa $VERSION needs"
fi

# --- SiMa's netboot files, from sima-cli's cache ---
if [ -z "$NETBOOT_DIR" ]; then
    # Newest first; cache directories are /tmp/sima-cli/netboot/<hex>/content.
    while IFS= read -r d; do
        if [ -f "$d/elxr-palette-modalix-$VERSION-arm64.img.gz" ] && [ -f "$d/fitImage" ] \
           && [ -f "$d/$CPIO" ] && [ -f "$d/netboot.scr.uimg" ]; then
            NETBOOT_DIR="$d"; break
        fi
    done < <(ls -1td /tmp/sima-cli/netboot/*/content 2>/dev/null)
fi
if [ -z "$NETBOOT_DIR" ]; then
    echo "ERROR: no sima-cli netboot cache for $VERSION under /tmp/sima-cli/netboot." >&2
    echo "       Fill it once (no board needed; answer n to any DevKit setup offer," >&2
    echo "       then type q at netboot>):" >&2
    echo "       sudo HOME=\$HOME $SIMA_CLI bootimg --boardtype modalix --fwtype elxr -v $VERSION --netboot" >&2
    exit 1
fi
NETBOOT_DIR="$(cd "$NETBOOT_DIR" && pwd)" || die "no directory $NETBOOT_DIR"
IMG="elxr-palette-modalix-$VERSION-arm64.img.gz"
for f in fitImage "$CPIO" "$IMG"; do
    [ -f "$NETBOOT_DIR/$f" ] || die "$NETBOOT_DIR has no $f: it is not SiMa's $VERSION netboot set"
done
files=(fitImage "$CPIO")
for f in "$NETBOOT_DIR"/modalix-som*.dtb; do [ -f "$f" ] && files+=("$(basename "$f")"); done
[ "${#files[@]}" -gt 2 ] || die "$NETBOOT_DIR has no modalix-som*.dtb"
extra=()
[ -f "$NETBOOT_DIR/overlays/secure-boot.dtbo" ] && extra+=("$NETBOOT_DIR/overlays/secure-boot.dtbo")
# sima-cli records every file's size when it fills the cache: catch a partial copy.
manifest="$(dirname "$NETBOOT_DIR")/manifest.json"
if [ -f "$manifest" ]; then
    python3 -I - "$manifest" "$NETBOOT_DIR" "${files[@]}" "$IMG" ${extra[@]:+overlays/secure-boot.dtbo} <<'PY' \
        || die "$NETBOOT_DIR does not match sima-cli's manifest"
import json, os, sys
sizes = {f["path"]: f["size"] for f in json.load(open(sys.argv[1]))["files"]}
bad = [n for n in sys.argv[3:] if sizes.get("content/" + n) != os.path.getsize(os.path.join(sys.argv[2], n))]
if bad:
    sys.exit("size differs from the manifest: " + " ".join(bad))
PY
else
    echo "WARNING: no sima-cli manifest next to $NETBOOT_DIR; file sizes not checked" >&2
fi
bytes=0
for f in "${files[@]}"; do bytes=$((bytes + $(stat -c %s "$NETBOOT_DIR/$f"))); done
# The 2.1.3 /boot had 357 MiB free for 316 MiB of 3.0.0 files: keep the margin small.
need=$((bytes + 8 * 1024 * 1024))
echo "==> SiMa $VERSION netboot files: $NETBOOT_DIR"

# --- SoM USB-C console ---
if [ -z "$SERIAL" ]; then
    shopt -s nullglob
    ids=(/dev/serial/by-id/usb-FTDI_FT230X_Basic_UART_*-if00-port0)
    shopt -u nullglob
    [ "${#ids[@]}" -eq 1 ] || die "found ${#ids[@]} FT230X consoles; plug in the SoM USB-C or set SERIAL=/dev/..."
    SERIAL="${ids[0]}"
fi
[ -e "$SERIAL" ] || die "no console at $SERIAL"
echo "==> console $SERIAL"

# --- SSH: one connection, throwaway host keys ---
CTL="$(mktemp -d)"
SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ControlMaster=auto -o "ControlPath=$CTL/cm" -o ControlPersist=300)
PFX=()
if command -v sshpass >/dev/null; then export SSHPASS="$SSH_PASS"; PFX=(sshpass -e); fi
# shellcheck disable=SC2317  # called by the EXIT trap
cleanup() {
    ssh -o "ControlPath=$CTL/cm" -O exit "$SSH_USER@$BOARD_IP" >/dev/null 2>&1 || true
    rm -rf "$CTL"
}
trap cleanup EXIT
rsh() { "${PFX[@]}" ssh "${SSH_OPTS[@]}" "$SSH_USER@$BOARD_IP" "$@"; }
# sudo on the board reads the password from stdin, so it is in no command line.
rsudo() { rsh "sudo -S -p '' $1" <<<"$SSH_PASS"; }

echo "==> checking $BOARD_IP over SSH"
info="$(rsh "echo rel=\$(sed -n 's/^SIMA_BUILD_VERSION *= *//p' /etc/buildinfo | head -n1)
echo home=\$HOME
echo boot=\$(findmnt -n -o SOURCE,FSTYPE,OPTIONS /boot)
echo home_free=\$(df -B1 --output=avail \"\$HOME\" | tail -n1)
echo addr=\$(ip -4 -o addr show to $BOARD_IP | awk '{print \$2, \$4}')")" \
    || die "no SSH to $SSH_USER@$BOARD_IP. On a stock boot the switch is still in reset:
       BOARD_IP=$BOARD_IP ./scripts/pab-v3-firstboot.sh"
field() { sed -n "s/^$1=//p" <<<"$info"; }

rel="$(field rel | cut -d_ -f1)"
[ -n "$rel" ] || die "could not read SIMA_BUILD_VERSION from /etc/buildinfo"
if [ "${SKIP_RELEASE_CHECK:-0}" != "1" ]; then
    version_ge "$rel" 2.1.3 || die "$BOARD_IP runs SiMa $rel. SiMa requires 2.1.3 before 3.0.
       On the board, with internet: sima-cli update -y (docs/sima-3.0-migration.md, section 7)"
    if version_ge "$rel" 3.0.0; then
        die "$BOARD_IP already runs SiMa $rel. This route was only worked out from 2.1.3;
       on 3.0 use sima-cli update --ip $BOARD_IP -v <version> from the host."
    fi
fi
echo "==> $BOARD_IP runs SiMa $rel"

read -r bsrc bfs bopts <<<"$(field boot)"
[[ "$bsrc" =~ ^/dev/mmcblk([0-9]+)p([0-9]+)$ ]] || die "/boot is on '$bsrc', not an eMMC partition"
UB_DEV="mmc ${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
[ "$bfs" = vfat ] || die "/boot is $bfs, not vfat"
[ "$(field home_free)" -ge "$need" ] 2>/dev/null || die "the board's home needs $need bytes free to stage the files"

read -r ifname cidr <<<"$(field addr)"
fallback=()
if [ "$ifname" = end0 ] && [ -n "$cidr" ]; then
    fallback=(--fallback-cidr "$cidr")
else
    echo "WARNING: $BOARD_IP is on ${ifname:-an unknown interface}, not end0: if the ramdisk gets no" >&2
    echo "         DHCP lease, this script cannot give it an address." >&2
fi

# --- stage ---
echo "==> copying $(( ${#files[@]} + ${#extra[@]} )) files ($((bytes / 1048576)) MiB) to /boot/$STAGE on $BOARD_IP"
(cd "$NETBOOT_DIR" && sha256sum "${files[@]}") > "$CTL/SHA256SUMS"
[ "${#extra[@]}" -eq 0 ] || (cd "$NETBOOT_DIR/overlays" && sha256sum secure-boot.dtbo) >> "$CTL/SHA256SUMS"
rhome="$(field home)"
[[ "$rhome" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "unexpected home directory on the board: '$rhome'"
src="$rhome/.ark-netboot"
rsh "rm -rf '$src' && mkdir '$src'"
(cd "$NETBOOT_DIR" && "${PFX[@]}" scp -q "${SSH_OPTS[@]}" "${files[@]}" "${extra[@]}" \
    "$CTL/SHA256SUMS" "$SSH_USER@$BOARD_IP:$src/")
# Runs as root on the board: one sudo, so no password prompt in between.
stage_sh="set -e
ro=0
trap 'if [ \$ro = 1 ]; then mount -o remount,ro /boot; fi' EXIT
case ',$bopts,' in *,ro,*) mount -o remount,rw /boot; ro=1 ;; esac
rm -rf '/boot/$STAGE'
avail=\$(df -B1 --output=avail /boot | tail -n1)
if [ \"\$avail\" -lt $need ]; then echo \"/boot has \$avail bytes free; needs $need\" >&2; exit 1; fi
mkdir '/boot/$STAGE'
cp '$src'/* '/boot/$STAGE/'
rm -f '/boot/$STAGE/SHA256SUMS'
sync
{ echo 3 > /proc/sys/vm/drop_caches; } 2>/dev/null || true
cd '/boot/$STAGE'
sha256sum --quiet -c '$src/SHA256SUMS'
rm -rf '$src'
echo STAGED"
b64="$(printf '%s\n' "$stage_sh" | base64 -w0)"
out="$(rsudo "sh -c \"\$(echo $b64 | base64 -d)\"")" || die "staging on $BOARD_IP failed${out:+: $out}"
[ "$(tail -n1 <<<"$out")" = STAGED ] || die "staging on $BOARD_IP did not finish: $out"
echo "==> staged and verified on $BOARD_IP:/boot/$STAGE ($UB_DEV in U-Boot)"

# --- log in to SiMa and cache sudo now, not with the ramdisk waiting ---
"$SIMA_CLI" login || true
sudo -v

# --- reboot into U-Boot and boot the ramdisk ---
IP_FILE="$CTL/ramdisk-ip"
# The reboot runs inside the driver, after it opens the console. A delayed
# systemd job lets SSH return before the link drops (as sima-cli does).
# shellcheck disable=SC2016  # expanded by the inner bash
ARK_SSH_PASS="$SSH_PASS" RAMDISK_PASS="$RAMDISK_PASS" python3 "$SCRIPT_DIR/pab-v3-uboot-ramdisk.py" \
    --serial "$SERIAL" --content "$NETBOOT_DIR" --dev "$UB_DEV" --dir "$STAGE" \
    --gpio-file "$GPIO_CMD" --ip-file "$IP_FILE" --log "$LOG" "${fallback[@]}" \
    -- bash -c 'printf "%s\n" "$ARK_SSH_PASS" | "$@"' reboot \
       "${PFX[@]}" ssh "${SSH_OPTS[@]}" "$SSH_USER@$BOARD_IP" "sudo -S -p '' systemd-run --on-active=2s /sbin/reboot" \
    || exit 1
read -r RAMDISK_IP BOOT_ID < "$IP_FILE"

# f <ip> in sima-cli skips its MAC check, so make sure that address is the
# ramdisk on this console and not another device on the LAN.
echo "==> checking that SSH at $RAMDISK_IP reaches the same ramdisk"
RD_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
         -o LogLevel=ERROR -o ControlMaster=no -o ControlPath=none)
got=""
for _ in 1 2 3 4 5 6; do
    got="$(SSHPASS="$RAMDISK_PASS" "${PFX[@]}" ssh "${RD_OPTS[@]}" "sima@$RAMDISK_IP" \
           cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"
    [ -n "$got" ] && break
    sleep 5
done
[ -n "$got" ] || die "no SSH to sima@$RAMDISK_IP. The ramdisk is running on the console; nothing was written."
[ "$got" = "$BOOT_ID" ] || die "SSH at $RAMDISK_IP reaches a different system (boot_id $got, console $BOOT_ID).
       Another device may hold that address: do not flash it. Nothing was written."

cat <<MSG

========================================================================
  SiMa's $VERSION netboot ramdisk is up at $RAMDISK_IP.
  sima-cli starts next (sudo: its TFTP server binds port 69).
   - It may offer a link-local address for a spare NIC, and list DevKits
     on the LAN to set up and reboot: answer n to both.
   - At netboot> type:

       f $RAMDISK_IP

     That programs tRoot and rewrites the whole eMMC (380 s on 2026-12-04).
   - Answer Y to reboot into eMMC, then type q.
========================================================================

MSG

rc=0
sudo HOME="$HOME" SIMA_CLI_CHECK_FOR_UPDATE=0 "$SIMA_CLI" bootimg --boardtype modalix \
    --fwtype elxr -v "$VERSION" --netboot || rc=$?
sudo chown -R "$(id -u):$(id -g)" "$HOME/.sima-cli" 2>/dev/null || true

[ "$rc" = 0 ] || echo "sima-cli exited with status $rc." >&2
cat <<MSG

If sima-cli printed "Flash completed" and rebooted the board, the SoM now
boots stock SiMa $VERSION, with the switch in reset again and a new SSH host
key. Then:
  ssh-keygen -R $RAMDISK_IP
  BOARD_IP=$RAMDISK_IP ./provision.sh PAB_V3 --serial
From 3.0.0: sima-cli update --ip $RAMDISK_IP -v 3.0.1 from the host, then
provision again (docs/sima-3.0-migration.md, section 7).
Console log: $LOG
MSG
exit "$rc"
