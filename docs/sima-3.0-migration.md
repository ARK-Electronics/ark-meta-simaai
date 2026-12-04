# SiMa 2.1.x → 3.0.1 migration (bench log)

Run on 2026-12-04 on a Just a Jetson with a 16 GB Modalix SoM (`Board-id: 0x3144`,
`MODALIX_SOM_16G`), USB-C console on the FT230X, carrier GbE straight to a USB
Ethernet adapter on the host (`192.168.1.10/24`). Host `sima-cli` 2.1.23.

Start: eLxr 12, SiMa 2.1.2 (`2.1.2_master_B3369`), `boot-0`/`boot-1` layout,
`ark-jaj` overlay 1.0.0 and ARK-OS 1.3.1. End: SiMa 3.0.1 (`3.0.1_master_B2798`)
on slot B, 3.0.0 on slot A as fallback, `ark-jaj` overlay loaded.

The netboot wipes eMMC. ARK-OS went with it, and there is no Debian 13 build of
`ark-os-modalix` yet.

## 1. 2.1.x → 2.1.3 (on the board, needs internet)

SiMa requires 2.1.3 before 3.0. Host-side `sima-cli update --ip` refuses
eLxr 2.x boards, so this runs on the board. The board was moved to a LAN with
DHCP for this step.

```bash
# on the board, as sima
sudo date -u -s @<host epoch>       # the clock read April; set it before downloading
sudo nmcli con up end0-dhcp
curl -fsSL https://artifacts.neat.sima.ai/sima-cli/linux-mac.sh | bash
/data/sima-cli/.venv/bin/sima-cli update -y
```

The installer needs a tty for `sudo` (`ssh -tt`). `sima-cli update -y` runs
`simaai-ota -f -o`. That installs the 2.1.3 packages, writes kernel, U-Boot
and tRoot (`SPI upgrade verified`), replaces the U-Boot environment (`-o`, so
the ARK `dtbos` is gone) and reboots. No SiMa login is needed: it is apt from
`repo.sima.ai`. About 5 minutes.

Do not run `simaai-ota --help`: it has no help flag and starts an upgrade.

## 2. 2.1.3 → 3.0.0 (netboot from the host)

Board back on the direct link at 192.168.1.20.

```bash
sima-cli login        # host; refreshes the saved token
DEVKIT_IP=192.168.1.20 ./scripts/flash_netboot.sh
```

The script now reads `SIMA_BUILD_VERSION` from `/etc/buildinfo` over SSH and
refuses a board below 2.1.3 (this board read `2.1.3_master_B4837` after
step 1).

`sima-cli` rewrites the 2.1.3 U-Boot environment over SSH (`boot_targets=net`),
reboots the board, serves TFTP, and flashes once the netboot ramdisk answers on
SSH. Answer `y` to the setup prompt.

Two things broke the unattended `--autoflash` on a direct link:

- TFTP of the 308 MB netboot rootfs took 4.5 minutes, longer than `sima-cli`
  waits for SSH.
- The 3.0 netboot ramdisk ignores the static address U-Boot was given
  (`netcfg=static` on its command line) and brings `end0` up link-local only
  (`169.254.x.x`). A host with only `192.168.1.10/24` cannot reach it.

Recovery: TFTP keeps running at the `netboot>` prompt. On the USB-C console log
in as `sima` / `edgeai`, then:

```bash
sudo ip addr add 192.168.1.20/24 dev end0     # ramdisk only, gone at next boot
```

and at the host's `netboot>` prompt type `f 192.168.1.20`. `sima-cli` checks the
MAC against the one it saved, copies `troot_blob.be` and the 1.7 GB image
(about 17 s), programs tRoot (`SPI upgrade verified (7720416 bytes)`), writes
eMMC, and offers to reboot into it. From the `y` at the setup prompt to the 3.0.0
login took about 25 minutes, including the manual recovery above.

Not tried: giving the host NIC a link-local address, or a DHCP server on the
link, either of which may let `--autoflash` finish on its own.

## 3. Stock 3.0.0

- Boots `tRoot booted eMMC slot A, boot partition 1`. U-Boot picks
  `modalix-som_16g.dtb` from the board id.
- Command line carries `simaai.bootdev=/dev/mmcblk0p1`. `boot.A` is mounted at
  `/boot` and `/var/uboot`.
- U-Boot keeps its environment in `uboot.env` on the boot partition of the
  slot tRoot booted (`CONFIG_ENV_IS_IN_FAT`, `env_fat_get_dev_part()` in
  SiMa's `board.c`), so `saveenv` and `fw_setenv` change only that slot. The
  update copies it to the new slot. The `CONFIG_ENV_IS_NOWHERE` comment in
  SiMa's `boot.scr` is out of date.
- `fw_printenv` reads `/var/uboot/uboot.env`; `dtbos` is empty.
- The live device tree has `__symbols__`, so overlays apply.
- **Networking:** `end0` has only `end0-dhcp` (autoconnect priority 200) and
  `end0-ll` (150). There is no static profile, so on a link without DHCP the
  board is reachable only at its link-local address. For the direct link:

  ```bash
  sudo nmcli con add type ethernet ifname end0 con-name end0-static \
      ipv4.method manual ipv4.addresses 192.168.1.20/24 ipv4.gateway 192.168.1.10 \
      connection.autoconnect-priority 300
  sudo nmcli con up end0-static
  ```

  The priority has to beat 200. The profile lives in `/data/overlay` and
  survives updates.

## 4. Provision on 3.0.0

```bash
ssh-keygen -R 192.168.1.20          # the flash changes the host key
./provision.sh JAJ sima@192.168.1.20
```

`install.sh` printed `booted from /dev/mmcblk0p1, mounted at /boot` and patched
`boot.A`'s `boot.scr.uimg`. After reboot U-Boot printed `applied ark-jaj.dtbo`
and the model was `ARK Just a Jetson with SiMa Modalix SoM`. The IMX219 probes
fail with `-121` when no cameras are attached.

## 5. 3.0.0 → 3.0.1 (from the host, no board internet)

```bash
sima-cli update --ip 192.168.1.20 -v 3.0.1
```

The host downloads the signed SWU and pushes it. With only the ARK files in the
overlay, `sima-cli` reported that package metadata matched and did not offer an
overlay reset. It warns that 207 local files in `/data/overlay/upper` will keep
shadowing the new slot: that is the overlay carrying over as designed. The
update writes slot B and the inactive tRoot copy, then asks for a reboot
(`--reboot` does it for you).

After the reboot: `tRoot booted eMMC slot B, boot partition 2`,
`simaai.bootdev=/dev/mmcblk0p2`, `3.0.1_master_B2798`, and
`sima-cli update --inspect` shows B running and valid with A (3.0.0) as
fallback. As expected, the model is back to `SiMa.ai Modalix SoM 16Gig Board`:
`boot.B` is stock. The ARK services, the static network profile and the stale
`/etc/ark_modalix` survive in the overlay.

The SSH host key changes with the update (it is part of the image, not the
overlay), so clear it again before provisioning.

## 6. Provision on 3.0.1

```bash
ssh-keygen -R 192.168.1.20
./provision.sh JAJ sima@192.168.1.20
```

`install.sh` printed `booted from /dev/mmcblk0p2, mounted at /boot` and patched
`boot.B`. A second run printed `boot script already requests ark-jaj.dtbo` and
changed nothing. After reboot: `applied ark-jaj.dtbo`, ARK model, no failed
units.

Carrier checks on 3.0.1 with the overlay:

- `scripts/i2c-jaj-test.sh`: FUSB301 at 0x25 on I2C0; 0x45, 0x50 (bound) and
  0x58 on I2C1.
- `/dev/spidev0.0` and `/dev/spidev1.0` exist.
- The `smifb` display driver loads; HDMI-A-1 reported `disconnected`, so there
  is no `fb0`.
- USB host and the USB4715 hub enumerate. There is no UDC (`/sys/class/udc`).
- Both IMX219 probes fail with -121: nothing answered at 0x10.

Only this JAJ with a UART1 SoM was tested. PAB, PAB V3 and No-UART1 SoMs
were not.

## Production notes

- SiMa publishes netboot images for 3.0.1 as well (`SDK3.0.1/.../
  modalix-tftp-boot-minimal.tar.gz` and `elxr-palette-modalix-3.0.1-arm64.img.gz`),
  so `bootimg -v 3.0.1 --netboot` should skip the 3.0.0 + update hop. Not run.
- `bootimg --images <dir>` flashes from pre-downloaded images, so a bench host
  needs no SiMa login at flash time.
- SiMa requires 2.1.3 before 3.0, for `bootimg -v 3.0.1` too. A stock SoM
  below 2.1.3 needs step 1 first, and that needs internet on the board
  (`repo.sima.ai`). A SoM that already runs 2.1.3 or 3.0 can go straight to
  the netboot.
