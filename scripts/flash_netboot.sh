#!/usr/bin/env bash
# Host-side Modalix eMMC flash via sima-cli netboot.
# Prerequisites:
#   - Ethernet cable: host <-> carrier GbE (or same L2 network)
#   - Host can sudo (TFTP binds port 69)
#   - SiMa developer login for image download
#   - Serial on /dev/ttyUSB0 @ 115200 (FTDI), unless DEVKIT_IP lets sima-cli
#     reboot the board into netboot over SSH
#
# Usage:
#   ./scripts/flash_netboot.sh                          # modalix elxr 3.0.0
#   DEVKIT_IP=192.168.1.20 ./scripts/flash_netboot.sh   # sima-cli reboots the board, then flashes
#   FWTYPE=yocto VERSION=2.1.3 ./scripts/flash_netboot.sh
#
# SiMa 3.0 is Debian 13 with A/B slots. SiMa requires a 2.1.x board to reach
# 2.1.3 first (`sima-cli update` on the board), then netboot 3.0.0 here. With
# DEVKIT_IP set, this script checks the board's release before it flashes.
# After the flash, `sima-cli update --ip <ip> -v 3.0.1` from the host moves it
# to the newest release. The ARK overlay is not on SiMa's image: provision it
# afterwards.
#
set -euo pipefail

VERSION="${VERSION:-3.0.0}"
FWTYPE="${FWTYPE:-elxr}"   # elxr | yocto
BOARDTYPE="${BOARDTYPE:-modalix}"
HOST_IP="${HOST_IP:-192.168.1.10}"
BOARD_IP="${BOARD_IP:-192.168.1.20}"
DEVKIT_IP="${DEVKIT_IP:-}"
IFACE="${IFACE:-}"
SIMA_CLI="${SIMA_CLI:-}"
# The 3.0 conversion and netboot pages ask for sima-cli 2.1.19 and 2.1.21.
SIMA_CLI_MIN="2.1.21"

version_ge() {
    [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

find_sima_cli() {
    local c
    # SiMa's current installer puts sima-cli in the venv. Older installs left
    # ~/.local/bin/sima-cli pointing at a pre-venv copy, so check the venv first.
    for c in "$HOME/.sima-cli/.venv/bin/sima-cli" "$HOME/.local/bin/sima-cli" \
             "$HOME/.sima-cli/bin/sima-cli" "$(command -v sima-cli || true)"; do
        if [ -n "$c" ] && [ -x "$c" ]; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

echo "==> Modalix netboot flash ($BOARDTYPE $FWTYPE $VERSION)"

if [ -z "$SIMA_CLI" ]; then
    SIMA_CLI="$(find_sima_cli || true)"
fi
if [ -z "$SIMA_CLI" ]; then
    echo "Installing sima-cli..."
    curl -fsSL https://artifacts.neat.sima.ai/sima-cli/linux-mac.sh | bash
    SIMA_CLI="$(find_sima_cli || true)"
fi
if [ -z "$SIMA_CLI" ] || [ ! -x "$SIMA_CLI" ]; then
    echo "ERROR: sima-cli not found (set SIMA_CLI=/path/to/sima-cli)" >&2
    exit 1
fi

V3=0
if version_ge "$VERSION" 3.0.0; then
    V3=1
    have="$("$SIMA_CLI" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1 || true)"
    if [ -z "$have" ] || ! version_ge "$have" "$SIMA_CLI_MIN"; then
        echo "ERROR: sima-cli ${have:-unknown} is older than $SIMA_CLI_MIN, which SiMa $VERSION needs." >&2
        echo "       curl -fsSL https://artifacts.neat.sima.ai/sima-cli/linux-mac.sh | bash" >&2
        exit 1
    fi
fi

# Optional: configure host NIC for direct cable netboot
if [ -n "$IFACE" ]; then
    echo "==> Configuring $IFACE -> $HOST_IP/24"
    sudo ip link set "$IFACE" up
    sudo ip addr flush dev "$IFACE" || true
    sudo ip addr add "$HOST_IP/24" dev "$IFACE"
fi

args=(bootimg --boardtype "$BOARDTYPE" --fwtype "$FWTYPE" -v "$VERSION" --netboot)

if [ "$V3" = "1" ] && [ -n "$DEVKIT_IP" ]; then
    # SiMa requires 2.1.3 before 3.0: the 3.0 ramdisk reprograms tRoot.
    # Read the running release over the same SSH login sima-cli uses.
    if [ "${SKIP_RELEASE_CHECK:-0}" != "1" ]; then
        ssh_cmd=(ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no
                 -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
        if command -v sshpass >/dev/null; then
            ssh_cmd=(sshpass -p "${SSH_PASS:-edgeai}" "${ssh_cmd[@]}")
        fi
        rel="$("${ssh_cmd[@]}" "${SSH_USER:-sima}@$DEVKIT_IP" \
                "sed -n 's/^SIMA_BUILD_VERSION *= *//p' /etc/buildinfo" 2>/dev/null \
                | head -n1 | cut -d_ -f1 || true)"
        if [ -z "$rel" ]; then
            echo "ERROR: could not read SIMA_BUILD_VERSION from $DEVKIT_IP over SSH." >&2
            echo "       SiMa requires the board to be on 2.1.3 or newer before 3.0." >&2
            echo "       Check it on the board, then rerun with SKIP_RELEASE_CHECK=1." >&2
            exit 1
        fi
        if ! version_ge "$rel" 2.1.3; then
            echo "ERROR: $DEVKIT_IP runs SiMa $rel. SiMa requires 2.1.3 before 3.0." >&2
            echo "       On the board, with internet: sima-cli update -y" >&2
            echo "       (docs/sima-3.0-migration.md, step 1)" >&2
            exit 1
        fi
        echo "==> $DEVKIT_IP runs SiMa $rel"
    fi
    # sima-cli SSHes to the running board, points it at this host and reboots
    # it into netboot, then writes eMMC once the ramdisk is up.
    args+=(--devkit "$DEVKIT_IP" --autoflash)
    echo "==> sima-cli will reboot $DEVKIT_IP into netboot and flash eMMC"
    echo "    If it times out waiting for SSH: the 3.0 netboot ramdisk comes up"
    echo "    link-local only. On the serial console (sima/edgeai):"
    echo "      sudo ip addr add $DEVKIT_IP/24 dev end0"
    echo "    then type 'f $DEVKIT_IP' at the netboot> prompt."
else
    if [ ! -e /dev/ttyUSB0 ]; then
        echo "WARNING: /dev/ttyUSB0 missing. The manual U-Boot steps below need the SoM console." >&2
    fi
    echo
    echo "========================================================================"
    echo "  SiMa requires the board to be on 2.1.3 or newer before 3.0."
    echo "  MANUAL STEP — serial console (second terminal):"
    echo "    picocom -b 115200 /dev/ttyUSB0"
    echo "    # reboot board, stop at U-Boot: Hit any key to stop autoboot"
    echo "    setenv ipaddr $BOARD_IP"
    echo "    setenv serverip $HOST_IP"
    echo "    setenv boot_targets net"
    echo "    saveenv"
    echo "    boot"
    echo
    echo "  saveenv writes uboot.env on the booted boot partition; the eMMC flash"
    echo "  replaces it with the image's own."
    echo "  sima-cli may list DevKits it finds on the LAN and offer to set one up"
    echo "  and reboot it: answer n to keep these steps manual."
    echo "  PAB V3: stock U-Boot cannot TFTP through the KSZ switch. Use"
    echo "  BOARD_IP=<ip> ./scripts/pab-v3-emmc-netboot.sh instead (not yet run on a"
    echo "  board; the manual steps are in docs/sima-3.0-migration.md, section 7)."
    echo "  A No-UART1 SoM on 3.0 ignores console input (bootdelay=-2, no Ctrl-C):"
    echo "  rerun with DEVKIT_IP=<board-ip> so sima-cli reboots it over SSH."
    echo
    echo "  After Linux nets in, return here and type: f"
    echo "========================================================================"
    echo
    read -r -p "Press Enter to start sima-cli netboot server (needs sudo)..."
fi

# Login may be interactive
"$SIMA_CLI" login || true

if [ "$V3" = "1" ]; then
    echo
    echo "After the flash: on the board, sima-cli update -v 3.0.1 (newest release),"
    echo "then ./provision.sh <TARGET> sima@<board-ip> for the ARK overlay."
    echo
fi

# sudo resets HOME to /root, where sima-cli has no login. Keep ours, then hand
# back whatever root wrote under ~/.sima-cli (token refresh, update checks).
rc=0
sudo HOME="$HOME" "$SIMA_CLI" "${args[@]}" || rc=$?
sudo chown -R "$(id -u):$(id -g)" "$HOME/.sima-cli" 2>/dev/null || true
exit "$rc"
