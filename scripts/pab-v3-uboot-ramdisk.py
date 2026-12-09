#!/usr/bin/env python3
"""Boot SiMa's netboot ramdisk on a PAB V3 from files on the eMMC /boot.

Run by pab-v3-emmc-netboot.sh, which stages the files first. Stock U-Boot
2.1.3 gets no DHCP reply through the PAB V3 KSZ8795 switch, so SiMa's TFTP
netboot cannot load these files. This loads them with `load mmc` instead and
otherwise follows SiMa's netboot.scr.uimg (docs/sima-3.0-migration.md,
section 7).

On the SoM USB-C console (DTR/RTS held off) it:
  1. runs the reboot command given after `--` and stops U-Boot at autoboot;
  2. runs the switch-release commands from gpios-ark-pab-v3.cmd;
  3. loads the DTB, the fitImage and the ramdisk. The ramdisk goes in 16 MiB
     pieces, because one 308 MB FAT load on U-Boot 2.1.3 came back corrupt.
     Every load must report the expected byte count and CRC32;
  4. boots it (bootm), logs in, checks root=/dev/ram0 and writes the
     ramdisk's IPv4 address to --ip-file.

It never runs saveenv. If a check fails before bootm, the board is left at
the U-Boot prompt and nothing has been written; `reset` boots its own OS.
"""
import argparse
import os
import re
import shlex
import struct
import subprocess
import sys
import time
import zlib

import serial

CHUNK = 0x1000000          # 16 MiB: every chunk loaded and matched on 2026-12-04
FIT_ADDR = 0x1100000000    # SiMa's netboot.scr.uimg: setenv fit_addr 0x1100000000
CPIO_NAME = "simaai-image-palette-modalix.cpio.gz"
PROMPT = re.compile(r"\n(?:sima\$|=>) \Z")
PROMPT_ANY = re.compile(r"(?:sima\$|=>) *\Z")
BYTES_READ = re.compile(r"^(\d+) bytes read", re.M)
CRC = re.compile(r"==> ([0-9a-f]{8})")
AUTOBOOT = re.compile(r"Hit any key to stop autoboot|autoboot in")
LINUX_FAIL = (r"Kernel panic", r"No working init found", r"Unable to mount root")


class Fail(Exception):
    pass


# How far the board got, for the message on failure.
STAGE = {"at": "start"}
HINTS = {
    "start": "The board was not rebooted.",
    "rebooted": "The board rebooted but U-Boot was not stopped: it boots its own OS.",
    "uboot": "The board is at the U-Boot prompt and nothing was booted or written. "
             "Type reset on the console (or power-cycle) to boot its own OS.",
    "linux": "bootm was sent; nothing was written to eMMC. If the ramdisk did not come up, "
             "power-cycle the board (on 2026-12-04 a panicked ramdisk reset itself after "
             "about 3 minutes) and it boots its own OS.",
    "ramdisk": "The netboot ramdisk is running; nothing was written to eMMC. Give it an address "
               "on the console (sima/edgeai: sudo ip addr add <ip>/24 dev end0), then run "
               "sima-cli bootimg --netboot and type f <ip>; or power-cycle to boot the board's own OS.",
}


def chunk_table(path, base, chunk=CHUNK):
    """[(addr, length, offset, crc32)], total size, whole-file CRC32."""
    rows, whole, off = [], 0, 0
    with open(path, "rb") as f:
        while True:
            data = f.read(chunk)
            if not data:
                break
            rows.append((base + off, len(data), off, zlib.crc32(data)))
            whole = zlib.crc32(data, whole)
            off += len(data)
    return rows, off, whole


def file_crc(path):
    crc = 0
    with open(path, "rb") as f:
        for data in iter(lambda: f.read(CHUNK), b""):
            crc = zlib.crc32(data, crc)
    return crc


def fit_kernels(path):
    """[(load address, size)] of the kernel images in a FIT, read from its FDT.

    bootm copies the kernel to that address, so nothing else may be loaded there.
    """
    with open(path, "rb") as f:
        hdr = f.read(40)
        magic, total, off_struct, off_strings = struct.unpack(">4I", hdr[:16])
        if magic != 0xd00dfeed:
            raise Fail("%s is not a FIT (FDT magic %08x)" % (path, magic))
        f.seek(0)
        blob = f.read(total)

    def string(off):
        return blob[off_strings + off:blob.index(b"\0", off_strings + off)].decode()

    pos, names, nodes, cur = off_struct, [], {}, None
    while True:
        tok, = struct.unpack_from(">I", blob, pos)
        pos += 4
        if tok == 1:                                    # FDT_BEGIN_NODE
            end = blob.index(b"\0", pos)
            names.append(blob[pos:end].decode())
            pos = (end + 4) & ~3
            cur = nodes.setdefault("/".join(names), {})
        elif tok == 2:                                  # FDT_END_NODE
            names.pop()
            cur = nodes.get("/".join(names))
        elif tok == 3:                                  # FDT_PROP
            length, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            name = string(nameoff)
            cur[name] = length if name == "data" else blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
        elif tok == 4:                                  # FDT_NOP
            continue
        elif tok == 9:                                  # FDT_END
            break
        else:
            raise Fail("%s: bad FDT token %d" % (path, tok))
    out = []
    for name, props in nodes.items():
        if name.count("/") == 2 and name.startswith("/images/") \
                and props.get("type", b"").rstrip(b"\0") == b"kernel" and "load" in props:
            size = props["data"] if "data" in props else int.from_bytes(props.get("data-size", b""), "big")
            out.append((int.from_bytes(props["load"], "big"), size))
    if not out:
        raise Fail("%s: no kernel image with a load address" % path)
    return out


def root_args(cmdline):
    return re.findall(r"(?:^|\s)root=(\S+)", cmdline)


def gpio_commands(path):
    """The U-Boot commands of gpios-ark-pab-v3.cmd, without comments or echo."""
    cmds = []
    for line in open(path):
        line = line.split("#", 1)[0].strip()
        if line and not line.startswith("echo "):
            cmds.append(line)
    return cmds


class Console:
    def __init__(self, port, log):
        s = serial.Serial()
        s.port, s.baudrate, s.timeout = port, 115200, 0.1
        s.dtr = False
        s.rts = False
        s.open()
        self.s = s
        self.log = open(log, "a", buffering=1, errors="replace")
        self.buf = ""

    def _read(self):
        data = self.s.read(1)               # waits up to the 0.1 s timeout
        if data:
            data += self.s.read(self.s.in_waiting)
            text = data.decode("utf-8", "replace")
            self.log.write(text)
            self.buf = (self.buf + text)[-200000:]

    def write(self, text):
        self.s.write(text.encode())
        self.s.flush()

    def drain(self, quiet=0.5, limit=5.0):
        end = time.monotonic() + limit
        last = len(self.buf)
        still = time.monotonic()
        while time.monotonic() < end and time.monotonic() - still < quiet:
            self._read()
            if len(self.buf) != last:
                last, still = len(self.buf), time.monotonic()

    def expect(self, patterns, timeout, fail=(), what=None):
        """Wait for the first pattern; return (index, text up to the match end)."""
        pats = [re.compile(p, re.S) if isinstance(p, str) else p for p in patterns]
        end = time.monotonic() + timeout
        while True:
            for f in fail:
                m = re.search(f, self.buf)
                if m:
                    raise Fail("console printed %r" % m.group(0))
            for i, p in enumerate(pats):
                m = p.search(self.buf)
                if m:
                    text = self.buf[:m.end()]
                    self.buf = self.buf[m.end():]
                    return i, text
            if time.monotonic() > end:
                raise Fail("no %s within %d s" % (what or patterns, timeout))
            self._read()

    def type_line(self, cmd):
        """Type a U-Boot command without Enter and require an exact echo.

        A dropped character could still leave a valid command (a shorter bootm
        length, say), so nothing runs until U-Boot has echoed every character.
        """
        self.buf = ""
        self.write(cmd)
        end = time.monotonic() + 3
        while len(self.buf) < len(cmd) and time.monotonic() < end:
            self._read()
        time.sleep(0.05)
        self._read()
        if self.buf != cmd:
            echoed = self.buf
            self.write("\x03")          # Ctrl-C drops the line; nothing runs
            self.drain(quiet=0.5, limit=3)
            raise Fail("console echoed %r for %r (dropped characters?); Enter was not sent"
                       % (echoed, cmd))

    def uboot(self, cmd, timeout=30):
        """Run one U-Boot command and return its output (echo and prompt removed)."""
        self.type_line(cmd)
        self.buf = ""
        self.write("\r")
        _, text = self.expect([PROMPT], timeout, what="U-Boot prompt after '%s'" % cmd)
        text = cmd + text
        lines = text.replace("\r", "").split("\n")
        if lines[0].strip() != cmd:
            raise Fail("console echoed %r for %r (dropped characters?)" % (lines[0], cmd))
        out = "\n".join(lines[1:-1])
        print("U> %s%s" % (cmd, ("\n   " + out.strip().replace("\n", "\n   ")) if out.strip() else ""))
        return out

    def sh(self, cmd, timeout=30):
        """Run a Linux shell command on the console and return its output."""
        tag = "ARK%d" % int(time.monotonic() * 1000)
        self.buf = ""
        # The tty echoes ARKn''_B; only the shell's output contains ARKn_B.
        self.write("echo %s''_B; %s; echo %s''_E\r" % (tag, cmd, tag))
        _, text = self.expect([tag + r"_B\r?\n(?:.*?)" + tag + "_E"], timeout,
                              what="output of '%s'" % cmd)
        out = text[text.rindex(tag + "_B") + len(tag) + 2:]
        return out[:out.rindex(tag + "_E")].replace("\r", "")


def env(con, name):
    out = con.uboot("printenv %s" % name)
    m = re.search(r"^%s=(.*)$" % re.escape(name), out, re.M)
    return m.group(1).strip() if m else None


def need_bytes(out, size, what):
    m = BYTES_READ.search(out)
    if not m or int(m.group(1)) != size:
        raise Fail("%s: expected %d bytes read, U-Boot said: %s" % (what, size, out.strip() or "nothing"))


def need_crc(con, addr, size, want, what):
    # No timing was logged for crc32 on 2026-12-04: allow 1 s per MiB.
    out = con.uboot("crc32 0x%x 0x%x" % (addr, size), 30 + size // 0x100000)
    m = CRC.search(out)
    if not m:
        raise Fail("%s: no CRC32 from U-Boot: %s" % (what, out.strip()))
    return int(m.group(1), 16) == want, m.group(1)


def load_checked(con, dev, addr, path, local, timeout=60):
    """load one whole file and require its size and CRC32 to match the local copy."""
    out = con.uboot("load %s 0x%x %s" % (dev, addr, path), timeout)
    need_bytes(out, os.path.getsize(local), path)
    want = file_crc(local)
    ok, got = need_crc(con, addr, os.path.getsize(local), want, path)
    if not ok:
        raise Fail("%s: CRC32 %s, expected %08x" % (path, got, want))


def no_error(out, what):
    if re.search(r"rror|Unknown command|Usage:|FDT_ERR|failed", out):
        raise Fail("%s: %s" % (what, out.strip()))


def stop_autoboot(con, wait):
    con.expect([AUTOBOOT], wait, fail=LINUX_FAIL, what="U-Boot autoboot prompt")
    end = time.monotonic() + 15
    while time.monotonic() < end:
        con.write(" ")
        try:
            con.expect([PROMPT_ANY], 0.3)
            break
        except Fail:
            continue
    else:
        raise Fail("could not stop autoboot (a No-UART1 SoM ignores console input)")
    con.drain()
    con.buf = ""
    con.write("\r")
    con.expect([PROMPT], 5, what="U-Boot prompt")


def overlaps(ranges):
    ranges = sorted(ranges)
    for (a0, a1, an), (b0, b1, bn) in zip(ranges, ranges[1:]):
        if b0 < a1:
            raise Fail("%s [0x%x, 0x%x) overlaps %s [0x%x, 0x%x)" % (an, a0, a1, bn, b0, b1))


def run(a):
    content = a.content
    cpio = os.path.join(content, CPIO_NAME)
    fit = os.path.join(content, "fitImage")
    dev, d = a.dev, a.dir.strip("/")

    print("==> CRC32 of the local fitImage and ramdisk")
    fit_size = os.path.getsize(fit)
    rows0, cpio_size, cpio_crc = chunk_table(cpio, 0)
    kernels = fit_kernels(fit)

    con = Console(a.serial, a.log)
    print("==> console %s, log %s" % (a.serial, a.log))
    con.drain(quiet=0.3, limit=2)
    con.buf = ""
    if a.reboot:
        print("==> rebooting the board")
        # Keep reading the console while the command runs: if SSH hangs after
        # scheduling the reboot, autoboot must not go by unseen.
        proc = subprocess.Popen(a.reboot)
        end = time.monotonic() + 60
        while proc.poll() is None and time.monotonic() < end and not AUTOBOOT.search(con.buf):
            con._read()
        if proc.poll() is None:
            proc.kill()
            print("!! the reboot command did not return; watching the console anyway")
        elif proc.returncode != 0 and not AUTOBOOT.search(con.buf):
            raise Fail("the reboot command failed (exit %d)" % proc.returncode)
        STAGE["at"] = "rebooted"
    print("==> waiting for U-Boot (up to %d s)" % a.wait)
    stop_autoboot(con, a.wait)
    STAGE["at"] = "uboot"
    print("==> stopped at U-Boot")

    print("==> releasing the KSZ8795 switch (%s)" % os.path.basename(a.gpio_file))
    for c in gpio_commands(a.gpio_file):
        no_error(con.uboot(c, 10), c)

    e = {n: env(con, n) for n in ("cpio_addr", "fdt_addr", "fdt_name", "fix_rootfs_cpio",
                                  "secure_boot_dtbo", "dtbo_addr", "dtb_resize")}
    for n in ("cpio_addr", "fdt_addr", "fdt_name", "fix_rootfs_cpio"):
        if not e[n]:
            raise Fail("U-Boot has no %s; this U-Boot is not the one the route was worked out on" % n)
    # Stock 2.1.3: setenv bootargs ${bootargs_common} netcfg=${netcfg} ... root=/dev/ram0 ...
    if not e["fix_rootfs_cpio"].startswith("setenv bootargs ") or root_args(e["fix_rootfs_cpio"]) != ["/dev/ram0"] \
            or re.search(r"saveenv|env save|;", e["fix_rootfs_cpio"]):
        raise Fail("fix_rootfs_cpio is not the stock macro: %s" % e["fix_rootfs_cpio"])
    cpio_addr, fdt_addr = int(e["cpio_addr"], 16), int(e["fdt_addr"], 16)
    dtb = os.path.join(content, e["fdt_name"])
    if not os.path.isfile(dtb):
        raise Fail("U-Boot wants %s, which the netboot image does not have" % e["fdt_name"])
    dtbo = None
    if e["secure_boot_dtbo"]:
        dtbo = os.path.join(content, "overlays", e["secure_boot_dtbo"])
        if not (os.path.isfile(dtbo) and e["dtbo_addr"] and e["dtb_resize"]):
            raise Fail("U-Boot sets secure_boot_dtbo=%s but the overlay, dtbo_addr or dtb_resize is missing"
                       % e["secure_boot_dtbo"])

    rows = [(cpio_addr + off, length, off, crc) for _, length, off, crc in rows0]
    ranges = [(cpio_addr, cpio_addr + cpio_size, "ramdisk"), (FIT_ADDR, FIT_ADDR + fit_size, "fitImage"),
              (fdt_addr, fdt_addr + os.path.getsize(dtb) + int(e["dtb_resize"] or "0x100000", 16), "DTB")]
    if dtbo:
        dtbo_addr = int(e["dtbo_addr"], 16)
        ranges.append((dtbo_addr, dtbo_addr + os.path.getsize(dtbo), "overlay"))
    ranges += [(load, load + size, "kernel (bootm copies it there)") for load, size in kernels]
    overlaps(ranges)

    out = con.uboot("ls %s %s" % (dev, d))
    have = {m.group(2): int(m.group(1)) for m in re.finditer(r"^\s*(\d+)\s+(\S+)\s*$", out, re.M)}
    want = {CPIO_NAME: cpio_size, "fitImage": fit_size, e["fdt_name"]: os.path.getsize(dtb)}
    if dtbo:
        want[e["secure_boot_dtbo"]] = os.path.getsize(dtbo)
    for name, size in want.items():
        if have.get(name) != size:
            raise Fail("%s %s/%s: U-Boot sees %s bytes, expected %d"
                       % (dev, d, name, have.get(name, "no file of"), size))

    no_error(con.uboot("setenv netcfg %s" % a.netcfg), "setenv netcfg")
    no_error(con.uboot("setenv nfs_linux_intf_cmd"), "setenv nfs_linux_intf_cmd")
    no_error(con.uboot("run fix_rootfs_cpio"), "run fix_rootfs_cpio")
    bootargs = env(con, "bootargs") or ""
    if root_args(bootargs) != ["/dev/ram0"] or "netcfg=%s" % a.netcfg not in bootargs.split():
        raise Fail("fix_rootfs_cpio did not give one root=/dev/ram0 and netcfg=%s: %s" % (a.netcfg, bootargs))

    load_checked(con, dev, fdt_addr, "%s/%s" % (d, e["fdt_name"]), dtb)
    no_error(con.uboot("fdt addr 0x%x" % fdt_addr), "fdt addr")
    if dtbo:
        # Untested: 2.1.3 U-Boot does not set secure_boot_dtbo.
        no_error(con.uboot("fdt resize %s" % e["dtb_resize"]), "fdt resize")
        load_checked(con, dev, dtbo_addr, "%s/%s" % (d, e["secure_boot_dtbo"]), dtbo)
        no_error(con.uboot("fdt apply 0x%x" % dtbo_addr), "fdt apply")

    load_checked(con, dev, FIT_ADDR, "%s/fitImage" % d, fit, 120)

    print("==> ramdisk: %d bytes in %d pieces, CRC32 %08x" % (cpio_size, len(rows), cpio_crc))
    for i, (addr, length, off, crc) in enumerate(rows):
        for attempt in range(1, a.retries + 2):
            out = con.uboot("load %s 0x%x %s/%s 0x%x 0x%x" % (dev, addr, d, CPIO_NAME, length, off), 120)
            need_bytes(out, length, "ramdisk piece %d" % i)
            ok, got = need_crc(con, addr, length, crc, "ramdisk piece %d" % i)
            if ok:
                break
            print("!! piece %d: CRC32 %s, expected %08x (attempt %d)" % (i, got, crc, attempt))
        else:
            raise Fail("ramdisk piece %d never matched its CRC32" % i)
    ok, got = need_crc(con, cpio_addr, cpio_size, cpio_crc, "ramdisk")
    if not ok:
        raise Fail("whole ramdisk CRC32 %s, expected %08x" % (got, cpio_crc))

    # All checks passed: from here the board leaves U-Boot.
    bootm = "bootm 0x%x#conf 0x%x:%x 0x%x" % (FIT_ADDR, cpio_addr, cpio_size, fdt_addr)
    con.type_line(bootm)
    con.buf = ""
    STAGE["at"] = "linux"
    con.write("\r")
    print("U> %s" % bootm)
    i, _ = con.expect([r"Starting kernel", PROMPT], 120, fail=(r"Bad Data Hash", r"Bad FIT"),
                      what="'Starting kernel'")
    if i == 1:
        raise Fail("bootm returned to the U-Boot prompt; see the log")
    print("==> kernel started; waiting for the console login (up to %d s)" % a.boot_wait)
    con.expect([r"login: "], a.boot_wait, fail=LINUX_FAIL, what="login prompt")
    time.sleep(2)
    con.drain(quiet=1, limit=10)
    con.buf = ""
    con.write(a.user + "\r")
    con.expect([r"[Pp]assword: ?"], 30, what="password prompt")
    con.write(a.password + "\r")
    time.sleep(3)
    con.drain(quiet=1, limit=10)
    if "Login incorrect" in con.buf:
        raise Fail("console login as %s failed" % a.user)

    cmdline = con.sh("cat /proc/cmdline")
    if root_args(cmdline) != ["/dev/ram0"]:
        raise Fail("this is not the netboot ramdisk: %s" % cmdline.strip())
    boot_id = re.search(r"[0-9a-f]{8}-[0-9a-f-]{27}", con.sh("cat /proc/sys/kernel/random/boot_id"))
    if not boot_id:
        raise Fail("could not read the ramdisk's boot_id")
    STAGE["at"] = "ramdisk"
    print("==> ramdisk is up (root=/dev/ram0)")

    ip = None
    end = time.monotonic() + a.dhcp_wait
    while time.monotonic() < end and not ip:
        out = con.sh("ip -4 -o addr show dev end0")
        addrs = [x for x in re.findall(r"inet (\d+\.\d+\.\d+\.\d+)/\d+", out) if not x.startswith("169.254.")]
        if addrs:
            ip = addrs[0]
        else:
            time.sleep(5)
    if not ip and a.fallback_cidr:
        print("==> no DHCP lease on end0; adding %s" % a.fallback_cidr)
        con.sh("printf '%%s\\n' %s | sudo -S -p '' ip addr add %s dev end0"
               % (shlex.quote(a.password), shlex.quote(a.fallback_cidr)))
        out = con.sh("ip -4 -o addr show dev end0")
        if a.fallback_cidr.split("/")[0] in re.findall(r"inet (\d+\.\d+\.\d+\.\d+)/", out):
            ip = a.fallback_cidr.split("/")[0]
    if not ip:
        raise Fail("the ramdisk has no IPv4 address on end0")
    con.sh("cat /sys/class/net/end0/speed 2>/dev/null || true")
    con.write("exit\r")
    with open(a.ip_file, "w") as f:
        f.write("%s %s\n" % (ip, boot_id.group(0)))
    print("==> ramdisk at %s" % ip)
    return bootm


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--serial")
    ap.add_argument("--content", help="sima-cli netboot content directory")
    ap.add_argument("--dev", default="mmc 0:3", help="U-Boot device:partition of /boot")
    ap.add_argument("--dir", default="ark-netboot", help="staged directory on that partition")
    ap.add_argument("--gpio-file")
    ap.add_argument("--log", default="pab-v3-uboot-ramdisk.log")
    ap.add_argument("--ip-file", help="gets '<ramdisk IPv4> <boot_id>'")
    ap.add_argument("--fallback-cidr", help="address to add on end0 if DHCP gives none")
    ap.add_argument("--netcfg", default="dhcp")
    ap.add_argument("--user", default="sima")
    ap.add_argument("--password", default=os.environ.get("RAMDISK_PASS", "edgeai"),
                    help="console password of SiMa's ramdisk (env RAMDISK_PASS)")
    ap.add_argument("--wait", type=int, default=300, help="seconds to wait for autoboot")
    ap.add_argument("--boot-wait", type=int, default=300, help="seconds from bootm to login:")
    ap.add_argument("--dhcp-wait", type=int, default=60)
    ap.add_argument("--retries", type=int, default=2, help="reloads of a piece whose CRC32 is wrong")
    ap.add_argument("--print-chunks", metavar="CPIO", help="print the load table for CPIO and exit")
    ap.add_argument("--cpio-addr", default="0x107d000000", help="with --print-chunks")
    ap.add_argument("reboot", nargs=argparse.REMAINDER,
                    help="-- command that reboots the board (omit if you reset it by hand)")
    a = ap.parse_args()
    if a.reboot and a.reboot[0] == "--":
        a.reboot = a.reboot[1:]

    if a.print_chunks:
        rows, size, crc = chunk_table(a.print_chunks, int(a.cpio_addr, 16))
        for i, (addr, length, off, c) in enumerate(rows):
            print("%d 0x%x 0x%x 0x%x %08x" % (i, addr, length, off, c))
        print("total 0x%x crc32 %08x" % (size, crc))
        return 0

    for n in ("serial", "content", "gpio_file", "ip_file"):
        if not getattr(a, n):
            ap.error("--%s is required" % n.replace("_", "-"))
    try:
        run(a)
    except Fail as e:
        print("ERROR: %s" % e, file=sys.stderr)
        print(HINTS[STAGE["at"]], file=sys.stderr)
        print("Console log: %s" % a.log, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
