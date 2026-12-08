#!/usr/bin/env bash
# Host-side helper: add netboot IP and launch sima-cli eLxr netboot for Modalix.
# Run with: sudo ./scripts/netboot-elxr-pab-v3.sh
#
# Note: plain `sudo` drops ~/.local/bin from PATH and sets HOME=/root, which
# breaks sima-cli. This script restores the invoking user's install.
set -euo pipefail
# Direct USB-Ethernet to the carrier RJ45. Do NOT put 192.168.1.10 on
# the office NIC (enp5s0 / wlp4s0) — that poisons ARP.
IFACE="${IFACE:-enx9c69d38062de}"
HOST_IP="${HOST_IP:-192.168.1.10}"
# SiMa 3.0.0 is the netboot image; `sima-cli update --ip <ip> -v 3.0.1` from
# the host afterwards moves it to the newest release. SiMa requires a 2.1.x
# board to be on 2.1.3 before it netboots 3.0. Stock U-Boot 2.1.3 cannot TFTP
# through the PAB V3 switch: for 3.0 on a PAB V3 use pab-v3-emmc-netboot.sh.
FWVER="${FWVER:-3.0.0}"

# Prefer the user who invoked sudo (sima-cli lives under their home)
if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    REAL_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
else
    REAL_HOME="${HOME}"
fi
export HOME="$REAL_HOME"
export PATH="${REAL_HOME}/.local/bin:${PATH}"
# No PYTHONPATH here: the old ~/.sima-cli/bin wrapper sets its own, and
# ~/.sima-cli/lib ahead of the venv would load the old sima_cli package.

echo "==> Adding $HOST_IP/24 on $IFACE (keeping existing addresses)"
ip addr show dev "$IFACE" | grep -q "inet $HOST_IP/" \
  || ip addr add "$HOST_IP/24" dev "$IFACE"

echo "==> Current addresses on $IFACE:"
ip -br addr show dev "$IFACE"

SIMA_CLI="${SIMA_CLI:-}"
if [ -z "$SIMA_CLI" ]; then
    # SiMa's current installer uses the venv; ~/.local/bin may still point at
    # an older pre-venv copy.
    if [ -x "${REAL_HOME}/.sima-cli/.venv/bin/sima-cli" ]; then
        SIMA_CLI="${REAL_HOME}/.sima-cli/.venv/bin/sima-cli"
    elif [ -x "${REAL_HOME}/.local/bin/sima-cli" ]; then
        SIMA_CLI="${REAL_HOME}/.local/bin/sima-cli"
    elif [ -x "${REAL_HOME}/.sima-cli/bin/sima-cli" ]; then
        SIMA_CLI="${REAL_HOME}/.sima-cli/bin/sima-cli"
    else
        SIMA_CLI="$(command -v sima-cli || true)"
    fi
fi
if [ -z "$SIMA_CLI" ] || [ ! -x "$SIMA_CLI" ]; then
    echo "sima-cli not found (looked in ${REAL_HOME}/.local/bin and PATH)" >&2
    exit 1
fi
echo "==> Using sima-cli: $SIMA_CLI (HOME=$HOME)"

# The 3.0 conversion and netboot pages ask for sima-cli 2.1.19 and 2.1.21.
version_ge() { [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
if version_ge "$FWVER" 3.0.0; then
    have="$("$SIMA_CLI" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1 || true)"
    if [ -z "$have" ] || ! version_ge "$have" 2.1.21; then
        echo "sima-cli ${have:-unknown} is older than 2.1.21, which SiMa $FWVER needs:" >&2
        echo "  curl -fsSL https://artifacts.neat.sima.ai/sima-cli/linux-mac.sh | bash" >&2
        exit 1
    fi
fi

cat <<MSG

========================================================================
  sima-cli netboot (Modalix eLxr $FWVER)
========================================================================
Just a Jetson (direct GbE): U-Boot TFTP works. At the SoM USB-C
console (FT230X, 115200, DTR/RTS off), U-Boot prompt sima$:

  setenv boot_targets net
  setenv ipaddr 192.168.1.20
  setenv serverip 192.168.1.10
  saveenv
  boot

PAB V3 (KSZ8795 10/100): stock U-Boot sets MAC SS=100M_MII at 100M
copper so TFTP sends no frames. One-time (close any serial console first):
  ./scripts/pab-v3-firstboot.sh
that unresets the KSZ over USB-C, brings Linux Ethernet at 100M, and
installs ark-pab-v3.dtbo. Yocto ark-pab-v3 U-Boot (SGMII 1G-MAC + XPCS
C37 patches + preboot=run ark_gpios) is what makes U-Boot TFTP match JAJ.

At the host netboot> prompt (only c / f / q — never U-Boot commands):
  c          # list clients
  f          # flash eMMC (wait until ramdisk SSH is up — U-Boot ping is not enough)
Then power-cycle. Stock eLxr U-Boot overwrites the SGMII patches; run
pab-v3-firstboot.sh again after a fresh flash. On 3.0.0: firstboot, then
from the host sima-cli update --ip 192.168.1.20 -v 3.0.1 (the direct link has
no internet). The update boots a stock slot, so firstboot again, then
./provision.sh PAB_V3.
========================================================================

MSG

exec "$SIMA_CLI" bootimg --boardtype modalix --fwtype elxr -v "$FWVER" --netboot
