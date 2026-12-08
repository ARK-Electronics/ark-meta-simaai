# ark-meta-simaai

ARK carrier support for a [SiMa.ai Modalix](https://sima.ai) SoM. The SoM keeps SiMa eLxr on eMMC; this repo adds the carrier device-tree overlay, USB/HDMI helpers, and (via Yocto) optional recovery images.

Workflow matches [`ark_jetson_kernel`](https://github.com/ARK-Electronics/ark_jetson_kernel): `setup.sh` → `build.sh` → `flash.sh`, plus `provision.sh` for a live eLxr board.

## Products

| Target | Carrier | Overlay |
|--------|---------|---------|
| `JAJ` | ARK Just a Jetson | live |
| `PAB` | ARK Jetson PAB | live |
| `PAB_V3` | ARK Jetson PAB V3 | live (KSZ 100M) |
| `CAN_PAB` | ARK Jetson CAN PAB | placeholder |

## SiMa release

Targets SiMa eLxr **3.0.x** (newest: 3.0.1, Debian 13). 3.0 boots A/B slots: eMMC `p1`/`p2` are per-slot vfat boot partitions, `p3` is LVM holding both rootfs volumes and `/data`. The root filesystem runs under OverlayFS, with the writable layer in `/data/overlay`. U-Boot's environment is `uboot.env` on the booted slot's boot partition (`fw_printenv` reads it through `/var/uboot`). The installer patches that slot's `boot.scr.uimg`.

- **2.1.x board → 3.0:** SiMa requires 2.1.3 first. On the board, `sima-cli update` to 2.1.3 (needs internet on the board). Then from the host, `DEVKIT_IP=<ip> ./scripts/flash_netboot.sh`, which runs `sima-cli bootimg -v 3.0.0 --netboot --devkit <ip> --autoflash`. Finish with `sima-cli update --ip <ip> -v 3.0.1` from the host. Needs host `sima-cli` 2.1.21 or newer. With `DEVKIT_IP` set, the script refuses a board below 2.1.3. This wipes eMMC and reprograms tRoot, the boot firmware that loads U-Boot. Tested on a JAJ on 2026-12-04: [docs/sima-3.0-migration.md](docs/sima-3.0-migration.md), including the manual step the netboot needed on a direct link.
- **PAB V3:** stock U-Boot cannot TFTP through the carrier's KSZ switch, so SiMa's netboot does not work in a PAB V3. Convert the SoM on a JAJ, or load SiMa's netboot ramdisk from eMMC as in the migration doc's PAB V3 section (done by hand 2026-12-04). `BOARD_IP=<ip> ./scripts/pab-v3-emmc-netboot.sh` scripts that route for a board on 2.1.3; it has not been run on a board yet.
- **PAB (Rev 2 SoM):** a board already on a 3.0.0 pre-release moved to 3.0.1 with `sima-cli update --ip <ip> -v 3.0.1` from the host, then `./provision.sh PAB`. That keeps `/data` and ARK-OS. Flight-controller MAVLink worked over USB on every boot. Over UART1 (`/dev/ttyS0`, TELEM2) it worked on only 8 of 15 SoM boots: on the others no bytes reached the SoC while PX4 was sending. That is open. Tested 2026-12-07: migration doc section 8. Don't add `--yes` to the update if the overlay should survive: when `sima-cli` flags the overlay, `--yes` resets it.
- **`simaai-ota` missing on 2.1.x:** `sima-cli update` needs `simaai-ota` from `simaai-palette-modalix`. The PAB V3 test board had lost that package after an unfinished `apt upgrade`. Check `command -v simaai-ota` first; the migration doc shows the reinstall.
- **Direct link:** stock 3.0 has no static profile on `end0` (only DHCP, then link-local). Add one at `192.168.1.20` with autoconnect priority above 200 (see the migration doc).
- **After every `sima-cli update`:** provision again. The update boots the other slot with a stock boot partition, so the overlay is gone. The userspace helpers and `/etc/ark_modalix` survive in the overlay, so check `/proc/device-tree/model` rather than the stamp. The SSH host key changes too: `ssh-keygen -R <ip>` before `./provision.sh`. PAB V3 has no Ethernet until the overlay is back: `BOARD_IP=<ip> ./provision.sh PAB_V3 --serial` releases the switch over the USB-C console and provisions (tested on 3.0.1).
- **Overlay selection:** the installer adds a default `dtbos` to the booted slot's `boot.scr.uimg`. SiMa's camera docs instead set `dtbos` with `fw_setenv` (`/var/uboot`). That value wins, so the installer warns when it is set to something else. ARK does not use `fw_setenv`: an update copies the running slot's `uboot.env` to the new slot, which would then ask for a `.dtbo` its stock boot partition does not have.
- **Yocto recovery image:** stays on `meta-simaai` 2.1.3. SiMa has not published a 3.0 Yocto layer.

## Provision a stock SoM

eLxr is already on the module. On a Debian/Ubuntu host, with SSH to the board (`sima` / `edgeai`):

```
curl -LO https://raw.githubusercontent.com/ARK-Electronics/ark-meta-simaai/main/packaging/provision_from_package.sh
chmod +x provision_from_package.sh
BOARD=sima@192.168.0.50 ./provision_from_package.sh jaj        # or pab / pab-v3
```

From a checkout of this repo:

```
./provision.sh JAJ sima@192.168.0.50
```

PAB V3 has no Ethernet until the overlay releases `SWITCH_RSTn`. USB-C console first (DTR/RTS off):

```
./provision.sh PAB_V3 --serial
```

That pokes the KSZ, then installs over SSH at `sima@192.168.1.20` (host NIC `192.168.1.10/24`).

After reboot:

```
cat /proc/device-tree/model
cat /etc/ark_modalix
```

ARK-OS is a separate Debian package (`ark-os-modalix-bookworm` from [ARK-OS](https://github.com/ARK-Electronics/ARK-OS)). It is built for Debian 12; SiMa 3.0 is Debian 13.

## Build an overlay package

Needs `device-tree-compiler` only — no Yocto.

```
./packaging/generate_package.sh JAJ
./packaging/publish_release.sh JAJ 1.0.0
```

See [packaging/README.md](packaging/README.md).

## Recovery image (optional)

Yocto image for eMMC rewrite, on SiMa 2.1.3 (`meta-simaai` 2.1.3, poky scarthgap-5.0.16). ~80 GB disk. Re-run `./setup.sh` to move an existing workspace to the pinned revisions.

```
SETUP_INSTALL_DEPS=1 ./setup.sh
./build.sh JAJ
./flash.sh JAJ --device /dev/sdX      # WIC to a host-attached disk (not the host root disk)
```

The 2.1.3 image keeps U-Boot on raw `u-boot0`/`u-boot1` partitions. A SoM converted to 3.0 has 3.0 tRoot, which loads U-Boot from the per-slot boot partitions. Expect the 2.1.3 image not to boot on such a SoM. This is untested.

`./flash.sh JAJ --netboot` does not flash this build. It netboots SiMa's stock eLxr 3.0.0 onto eMMC with `sima-cli`. That wipes the board and reprograms tRoot. `FWTYPE=yocto VERSION=2.1.3` selects SiMa's 2.1.3 Yocto image instead.

Bring-up notes: [docs/bringup-jaj.md](docs/bringup-jaj.md), [docs/bringup-pab-v3.md](docs/bringup-pab-v3.md).
