# SiMa 2.1.x → 3.0.1 migration (bench log)

Run on 2026-12-04 on a Just a Jetson with a 16 GB Modalix SoM (`Board-id: 0x3144`,
`MODALIX_SOM_16G`), USB-C console on the FT230X, carrier GbE straight to a USB
Ethernet adapter on the host (`192.168.1.10/24`). Host `sima-cli` 2.1.23.

Start: eLxr 12, SiMa 2.1.2 (`2.1.2_master_B3369`), `boot-0`/`boot-1` layout,
`ark-jaj` overlay 1.0.0 and ARK-OS 1.3.1. End: SiMa 3.0.1 (`3.0.1_master_B2798`)
on slot B, 3.0.0 on slot A as fallback, `ark-jaj` overlay loaded.

The netboot wipes eMMC. ARK-OS went with it, and there is no Debian 13 build of
`ark-os-modalix` yet.

Sections 1 to 6 are the JAJ. Section 7 is a PAB V3 converted the same day,
which needed a different route to 3.0. Section 8 is a PAB with a Rev 2 SoM,
moved from a 3.0.0 pre-release to 3.0.1 on 2026-12-07.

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

## 7. PAB V3

Same day, a Jetson PAB V3 with another 16 GB UART1 SoM (`Board-id: 0x3144`).
Its Ethernet goes through the carrier's KSZ8795 switch to the office LAN
(DHCP, `192.168.7.143`); the host reached it over WiFi. Start: SiMa 2.1.2,
`ark-pab-v3` overlay 1.0.0, ARK-OS 1.3.0. End: 3.0.1 on slot B, 3.0.0 on
slot A, `ark-pab-v3` overlay loaded on both.

The switch stays in reset until something drives `SWITCH_RSTn`, so `end0` is
down on every stock boot: after the 2.1.3 update, after the flash and after the
3.0.1 update, until the overlay is installed again. Each time the board was
stopped at U-Boot on the USB-C console and the commands in
`recipes-bsp/u-boot/files/gpios-ark-pab-v3.cmd` were run before `boot`. The
stock kernel then gets a 100 Mb/s link and a DHCP lease without the overlay.
The repo's Linux-side route works too: on a stock 3.0.1 boot,
`BOARD_IP=192.168.7.143 ./provision.sh PAB_V3 --serial` released the switch
through `/dev/mem` from the console, set that address, and installed the
overlay over SSH. Without `BOARD_IP` it uses the direct-link `192.168.1.20`.

### 2.1.2 → 2.1.3

`sima-cli update -y` stopped at once with `sudo: simaai-ota: command not
found`, before changing anything. `simaai-ota` comes from
`simaai-palette-modalix`, which was not installed. The board's logs show:

- an `apt upgrade` on 2026-08-21 19:11 that never finished (no end in the apt
  history). It moved 14 SiMa userland packages to 2.1.3 but left the kernel,
  U-Boot and tRoot on 2.1.2, and `simaai-palette-modalix` 2.1.3 only unpacked;
- `simaai-palette-modalix` removed at 22:56:41 by a direct `dpkg` call (no apt
  history entry), 20 s before an ARK-OS install started. The ARK-OS install's
  apt entry removes nothing. The logs do not say what removed it.

`simaai-palette-modalix` 2.1.3 depends on `fluent-bit` exactly 5.1.1, and the
Fluent Bit repository now offers 5.2.1, so it has to be pinned:

```bash
sudo apt-get install simaai-palette-modalix=2.1.3 fluent-bit=5.1.1   # removed nothing
/data/sima-cli/.venv/bin/sima-cli update -y
```

The update then ran as on the JAJ: tRoot `SPI upgrade verified (2968976
bytes)`, U-Boot build 4837. ARK-OS stayed installed until the flash.

### Stock U-Boot does not netboot through the switch

On U-Boot 2.1.3, after the GPIO commands, `dhcp` sent 17 BOOTP requests and
got no answer; Linux on the same boot got a link and a lease right away.
The likely reason, from [`bringup-pab-v3.md`](bringup-pab-v3.md): stock
U-Boot sets the MAC to 100M when the copper link is 100M, where the ARK U-Boot
patches keep it at 1G GMII. This was not traced further. So the TFTP netboot (`flash_netboot.sh`,
`netboot-elxr-pab-v3.sh`) cannot load SiMa's netboot image on a PAB V3 with
stock U-Boot.

### 2.1.3 → 3.0.0: SiMa's netboot ramdisk loaded from eMMC

U-Boot only has to load the netboot kernel, DTB and ramdisk; once the switch
is released the ramdisk has a link. So the files went onto the 2.1.3 `/boot`
(512 MB vfat, 357 MB free) and U-Boot loaded them with `load mmc` in place of
`tftp`, otherwise following SiMa's `netboot.scr.uimg`.

`scripts/pab-v3-emmc-netboot.sh` now does steps 1 to 3 and starts `sima-cli`
for step 4, where you still type `f <ip>`:

```bash
BOARD_IP=192.168.7.143 ./scripts/pab-v3-emmc-netboot.sh   # board on 2.1.3, SSH up
```

It refuses a board below 2.1.3 or already on 3.0. It copies the files to
`/boot/ark-netboot` and checks their sha256 there. Every U-Boot `load` must
report the expected byte count and CRC32 (a bad ramdisk piece is reloaded up
to twice), otherwise it stops at the U-Boot prompt without `bootm`. Each
command is typed and its echo checked before Enter. It never runs `saveenv`.
Before it prints `f <ip>` it checks that SSH at that address reaches the
ramdisk on the console (same `boot_id`), because `f <ip>` skips sima-cli's MAC
check. It has only been run against a simulated U-Boot console and an SSH
container standing in for the board, not on a PAB V3 yet. The steps below are
the manual run it was written from.

1. Copy `fitImage`, `simaai-image-palette-modalix.cpio.gz` and
   `modalix-som_16g.dtb` (332 MB) from the `sima-cli` netboot cache
   (`/tmp/sima-cli/netboot/<id>/content/`, filled by any
   `sima-cli bootimg -v 3.0.0 --netboot` run) to `/boot/netboot30/`.
2. On the host, run `./scripts/flash_netboot.sh` without `DEVKIT_IP`.
   `sima-cli` 2.1.23 offers to give a spare host NIC a permanent link-local
   address, then lists the DevKits it finds on the LAN and offers to
   reconfigure and reboot the one you pick. Answer `n` to both; it then waits
   at `netboot>`.
3. Stop the board at U-Boot, run the GPIO commands, then:

   ```
   setenv netcfg dhcp
   setenv nfs_linux_intf_cmd
   run fix_rootfs_cpio
   load mmc 0:3 ${fdt_addr} netboot30/modalix-som_16g.dtb
   fdt addr ${fdt_addr}
   load mmc 0:3 0x1100000000 netboot30/fitImage
   # ramdisk in 16 MiB pieces: load mmc 0:3 <addr> <file> <bytes> <offset>
   load mmc 0:3 0x107d000000 netboot30/simaai-image-palette-modalix.cpio.gz 0x1000000 0x0
   load mmc 0:3 0x107e000000 netboot30/simaai-image-palette-modalix.cpio.gz 0x1000000 0x1000000
   ...                                    # 19 loads for the 3.0.0 ramdisk
   load mmc 0:3 0x108f000000 netboot30/simaai-image-palette-modalix.cpio.gz 0x5b050e 0x12000000
   crc32 0x107d000000 0x125b050e          # must match the file's CRC32 (eb8b0b6a)
   bootm 0x1100000000#conf 0x107d000000:125b050e ${fdt_addr}
   ```

   `0x107d000000` is the 2.1.3 `cpio_addr`; `bootm` checks the FIT's sha256
   but nothing checks the ramdisk, hence the `crc32`.
4. The ramdisk took a DHCP lease (`netcfg=dhcp`) at the board's usual address.
   At `netboot>`: `f 192.168.7.143`. `sima-cli` copied the tRoot blob and the
   1.7 GB image, programmed tRoot (`SPI upgrade verified (7720416 bytes)`),
   wrote eMMC in 380 s and rebooted. With an IP given and no `--devkit` setup,
   `f` skips the MAC check and only requires `root=/dev/ram0` on the board.

One `load` of the whole 308 MB ramdisk does not work on U-Boot 2.1.3: two such
loads of the same file gave two different CRC32s, neither the file's, and the
kernel panicked with `No working init found`. About three minutes later the
board reset itself (probably a watchdog) and booted 2.1.3 again. The 23 MB `fitImage` loads
fine in one piece (its hash checks out), and all nineteen 16 MiB loads matched
the file.

The flash rewrites the partition table, so `netboot30/` is gone afterwards.

### 3.0.0 and 3.0.1

- First boot of 3.0.0 (slot A, U-Boot build 2499): GPIO commands at U-Boot,
  DHCP lease, `ssh-keygen -R 192.168.7.143`, `./provision.sh PAB_V3
  sima@192.168.7.143`. On the next boot U-Boot printed `applied
  ark-pab-v3.dtbo`, the overlay's hogs held `switch_rst_n` and `sw_pmen` high,
  and `end0` came up at 100 Mb/s with no help.
- `sima-cli update --ip 192.168.7.143 -v 3.0.1` from the host ran as on the
  JAJ (209 overlay files kept, slot B). Slot B's boot partition is stock, so
  `end0` was down again: GPIO commands at U-Boot, `ssh-keygen -R`, provision,
  reboot.
- `sima-cli update --ip 192.168.7.143 --inspect`: B running and valid, A
  (3.0.0) fallback, no upgrade pending.

Checks on 3.0.1 with the overlay:

- `end0` 100 Mb/s full duplex with an office DHCP lease.
- FUSB301 at 0x25 on I2C0 and the EEPROM at 0x50 on I2C1 bound; the unique ID
  at 0x58 reads back.
- No failed units.
- Both IMX219 probes fail with -121, HDMI reports `disconnected` (`smifb`
  loaded), no FMU on USB, no NVMe. The 2.1.2 baseline on this board was the
  same: no cameras, monitor, flight controller or NVMe were attached.
- No `spidev`; the PAB V3 overlay defines none.

To power down at the end, `systemctl poweroff` did not turn the SoM off. It
reset and booted again, then reset itself three more times at exactly 60 s
intervals (tRoot boot-attempt count stayed 0, no shutdown messages), then
stayed up. The cause was not found. `systemctl halt` reached `reboot: System
halted` with all filesystems unmounted, and the supply was switched off after
that.

## 8. PAB, Rev 2 SoM (2026-12-07)

A Jetson PAB with a Modalix Rev 2 SoM, whose UART and USB layout was changed
for the PAB. `/etc/hwrevision` reads board ID `0x154`. U-Boot picks the
No-UART1 DTB by itself (`SiMa.ai Modalix SoM 16Gig No UART1 Board`,
`console=ttynull`); the environment sets no `fdt_name`. The board was on the
office LAN (DHCP, `192.168.7.226`) with no SoM console attached, so all of
this went over SSH.

Start: SiMa `3.0.0_develop_B1307`, a pre-release build, on slot A, with a dev
build of the PAB overlay and ARK-OS `1.3.1+bianca`. The A/B control block was
still at its factory default, and Linux saw about 5 GB of RAM. `/data/overlay`
held 5.7 GB (204,000 entries): ARK-OS plus packages installed with apt (build
tools, Python 3.13, MAVSDK). Of SiMa's files it held only two edited configs,
`/etc/simaai_evlog.json` and `/etc/simaai_evtrace.json`.

The board was already on 3.0, so it took the host-side A/B update, not a
netboot. That keeps `/data` and ARK-OS, and the develop build stays in slot A
as the fallback:

```bash
sima-cli update --ip 192.168.7.226 -v 3.0.1 --dryrun
sima-cli update --ip 192.168.7.226 -v 3.0.1     # answer y to install into slot B
```

- `sima-cli` could not analyze this overlay (`findmnt --mountpoint /oldroot`
  fails on the develop build), so it neither offered nor warned about an
  overlay reset. Do not add `--yes` on a board whose overlay you want to keep:
  when `sima-cli` does flag the overlay, `--yes` chooses the overlay reset.
- SiMa's pre-update step prints every overlay entry before it writes
  anything. With 204,000 entries that took about 10 minutes.
- The update programmed tRoot (`SPI upgrade verified (7654880 bytes)`), wrote
  slot B and initialized the control block.

After the reboot: `3.0.1_master_B2798` on slot B, `end0` at 1 Gb/s with the
same lease, 13.7 GB of RAM visible. The PAB needs no overlay for Ethernet: the
SoM's Marvell 88E1510 drives the jack through magnetics, with no switch
(carrier schematic Rev 3.0, sheet 15). The ARK-OS
services came back from the overlay. `mavlink-router`, which had failed on the
develop build, runs now; why was not established. The develop build had VLAN
`end0.100` (192.168.100.20/24) up. 3.0.1 ships that profile,
`end0.100-static`, with `autoconnect=false`, so it stays down. `dpkg` still
lists the develop build's SiMa packages and warns about missing file lists
(`simaai-common`, `appcomplex`), because the overlay's package database
shadows the new slot's. `apt` therefore sees the develop versions, not 3.0.1's.

`ssh-keygen -R 192.168.7.226`, then `./provision.sh PAB sima@192.168.7.226`
patched slot B's boot script and left `fdt_name` to the SoM id. The overlay was
built from `112f965` plus a change, committed on 2026-12-08, that leaves
`FMU_RST_REQ` unhogged. Checks on 3.0.1 with the overlay:

- Model `ARK Jetson PAB with SiMa Modalix SoM`. The camera PWDN, `VBUS_SENSE`
  and USB-A VBUS hogs are high; `fmu_rst_req` is named and not hogged.
- The PAB has no FUSB301: its SoM USB0 goes through an FSUSB42 mux to either
  the FMU or the Micro USB port (sheet 10). The overlay tested here still
  declared one at 0x25 on I2C0 (copied from the JAJ); nothing answered.
  The JAJ USB helper (`ark-jaj-usb.service`, from this repo's package, not
  ARK-OS) logged `FUSB301 not found` and skipped Type-C. The overlay audit below
  removed the node, and the PAB package no longer installs the helper.
- EEPROM at 0x50 on I2C1 (`at24` bound, blank); its unique ID at 0x58 reads
  back. TCA9546 at 0x70, four IMX219 clients at 0x10 (no sensor answered:
  -121), `spidev0.0`, NVMe (477 GB).
- No failed units.
- Flight controller (ARK FMU v6S, PX4):
  - USB: the FMU enumerates. The mux hands USB0 to the Micro USB port only
    while that port has VBUS. A Micro USB cable was plugged in but supplied
    none, so the FMU kept the link. Through ARK-OS's `mavlink-router` (UDP 14550)
    its HEARTBEAT arrives, and a `MAV_CMD_REQUEST_MESSAGE` for
    `AUTOPILOT_VERSION` is answered.
  - UART: PX4 runs MAVLink on TELEM2 in Onboard mode at 921600
    (`MAV_1_CONFIG` 102, `MAV_1_MODE` 2, `SER_TEL2_BAUD` 921600). SoM UART1
    (SODIMM 203/205) is wired to TELEM2 (sheet 11). On `/dev/ttyS0`
    (`401a000.uart`), the HEARTBEAT arrives and the
    `AUTOPILOT_VERSION` request is answered, on boots where the link comes
    up at all (see "TELEM2 after a SoM reboot" below). `ttyS1` and `ttyS2`
    are silent.
- `sima-cli update --ip 192.168.7.226 --inspect`: B running and valid, A
  (`3.0.0_develop_B1307`) fallback and valid, no upgrade pending, not rolled
  back. It prints the slot table at once, then spends over 10 minutes
  analyzing the overlay.

### Overlay audit against the schematics

The same day, all three overlays were checked against their schematics (JAJ
Rev 2.0, PAB Rev 3.0, PAB V3 Rev 3.0) to drop anything the board does not have:

- PAB: removed the FUSB301 node, and `uart13` with its `serial2` alias.
  SODIMM 207/209, where `uart13` sits, are TELEM2's RTS/CTS to the FMU
  (R165/R166, sheet 11), not a spare UART as on the JAJ. Also dropped
  `i2c-mux,deselect-on-exit`, which the pca954x driver does not read, and
  corrected the comments (I2C0 goes to J36; SPI0 is level-shifted to J21 at
  3.3 V; UART0 only reaches Key E J30; SODIMM 112 is SPI1_CS1#; USB0_VBUS_DETn
  is Q10's open drain).
- JAJ and PAB V3: every node matches the board, FUSB301 included (JAJ U24,
  PAB V3 U9). JAJ comments corrected (no 40-pin header, I2C pull-ups are on the
  SoM, shunt is R9, I2C2 goes to Key E J30, UART0 to J5).
- All three: EEPROM `pagesize` 16 → 8. The AT24CSW010 writes at most 8 bytes
  per page, so 16 could corrupt a write that crosses a page.

Each new overlay applies to all six 3.0.1 base DTBs, and the decompiled
difference from the old one is exactly the items above. Only the PAB was
booted with its new overlay (again with the local `FMU_RST_REQ` change):
model, hogs, EEPROM (`pagesize` 8 live, ID
reads back), camera mux, `spidev0.0`, NVMe, FMU USB and MAVLink over USB as
before, no FUSB301 node, `uart13` disabled, no failed units. The JAJ and
PAB V3 overlays were not booted (comment and `pagesize` changes only).

### FMU reset (2026-12-08)

ARK-OS resets the FMU by pulsing `fmu_rst_req` high for 100 ms
(`/usr/lib/ark-os/scripts/fmu_gpio.py`). It needs the line named and not
hogged, as `ark-pab.dtso` now leaves it; a gpio-hog makes the request fail
with EBUSY. Tested on this PAB with ARK-OS `1.3.1+bianca`:

- `reset_fmu_fast.py` run directly, and the Autopilot page's `/reset-fmu` and
  `/reset-fmu-bootloader` through nginx: each time the FMU's
  `SYSTEM_TIME.time_boot_ms` restarted from zero and USB re-enumerated as
  `ARK BL FMU v6S.x` for about 5 s, then as `ARK FMU v6S.x`.
- A cold power-up and a warm SoM reboot did not reset the FMU: its uptime
  carried on, with one USB enumeration at boot.
- The line reads low when idle. After the first pulse the SoC keeps driving it
  low instead of leaving it to the pulldown.
- libgpiod 2.2.1's `gpioset` rejects the `--mode=time` that `fmu_gpio.py` tries
  first, so every reset logs that error before the gpio chardev ioctl does the
  pulse.
- `mavlink-router` exits when the FMU's USB device goes away, and systemd
  restarts it about twice per reset. Its unit allows 5 starts in 60 s, so
  three resets inside a minute leave it failed until `systemctl reset-failed`
  and a start, or a reboot. The reset still reports success.

### TELEM2 after a SoM reboot (open)

Over 15 SoM reboots that day, MAVLink from TELEM2 reached `/dev/ttyS0` on 8
and nothing arrived on 7. On a silent boot PX4's `mavlink status` shows
instance 1 (TELEM2, Onboard) sending about 21 KB/s with flow control off, the
FMU has not restarted, and the SoC UART counts `rx:0`: no edges reach it. The
pad configuration of SIO1 pins 4/5 is the same on good and silent boots. It
happened with `uart13` on and off, and with SiMa's `usb_uart60` hog kept or
overridden, so it is not the overlay. A reboot that brings the link up keeps
it up. The cause is not known; the UART1 path between the carrier level
shifter U24 and the SoC on this Rev 2 SoM is the suspect. MAVLink over USB
worked on every boot.

Tested on 3.0.1 so far: JAJ and PAB V3 with 16 GB UART1 SoMs, and this PAB
with a Rev 2 No-UART1 SoM. CAN PAB and other SoMs were not.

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
- `sima-cli update --yes` resets the overlay whenever `sima-cli` flags it.
  Leave `--yes` off on boards with software to keep (section 8).
- Before `sima-cli update` on any 2.1.x board that was changed after it was
  flashed, check `command -v simaai-ota`. If it is missing, reinstall
  `simaai-palette-modalix` as in section 7.
- PAB V3: stock U-Boot cannot TFTP through the KSZ switch, so its SoMs need the
  eMMC route in section 7 (`scripts/pab-v3-emmc-netboot.sh`, not yet run on a
  board) or a conversion on a JAJ or SiMa DevKit before they go into the PAB
  V3. Converting on a JAJ uses SiMa's netboot unchanged.
