"""QEMU+OVMF test: boot live EFI from a USB stick, install to a second disk, reboot into it."""
import pexpect, sys, os, shutil, re, subprocess, time
Q = os.path.expanduser("~/qt")
live_efi = sys.argv[1]
target_kind = sys.argv[2] if len(sys.argv) > 2 else "usb"   # usb | sd
password = sys.argv[3] if len(sys.argv) > 3 else ""
swap = sys.argv[4] if len(sys.argv) > 4 else "0"

# Live "USB stick": FAT with EFI/BOOT/BOOTX64.EFI
img = f"{Q}/live-{target_kind}.img"
if os.path.exists(img): os.remove(img)
subprocess.run(["mkfs.vfat", "-C", "-n", "LIVE", img, str(64*1024)], check=True, stdout=subprocess.DEVNULL)
subprocess.run(["mmd", "-i", img, "::/EFI", "::/EFI/BOOT"], check=True)
subprocess.run(["mcopy", "-i", img, live_efi, "::/EFI/BOOT/BOOTX64.EFI"], check=True)
disk = f"{Q}/target-{target_kind}.img"
if os.path.exists(disk): os.remove(disk)
subprocess.run(["truncate", "-s", "8G", disk], check=True)
# Pretend an old OS is on it: an old GPT with one partition (like Lubuntu's ESP + root).
subprocess.run(["sgdisk", "-n", "1:2048:+300M", "-t", "1:ef00", "-c", "1:EFI old", "-n", "2:0:0", "-c", "2:lubuntu", disk], check=True, stdout=subprocess.DEVNULL)
shutil.copy("/usr/share/OVMF/OVMF_VARS_4M.fd", f"{Q}/vars-{target_kind}.fd")

def qemu():
    args = ["qemu-system-x86_64", "-machine", "q35", "-m", "2048", "-smp", "2", "-cpu", "Nehalem", "-nographic",
        "-drive", "if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd",
        "-drive", f"if=pflash,format=raw,file={Q}/vars-{target_kind}.fd",
        "-device", "qemu-xhci,id=xhci",
        "-drive", f"if=none,id=live,format=raw,file={img}", "-device", "usb-storage,bus=xhci.0,drive=live"]
    if target_kind == "usb":
        args += ["-drive", f"if=none,id=tgt,format=raw,file={disk}", "-device", "usb-storage,bus=xhci.0,drive=tgt"]
    else:
        args += ["-device", "sdhci-pci", "-drive", f"if=none,id=tgt,format=raw,file={disk}", "-device", "sd-card,drive=tgt"]
    return pexpect.spawn(args[0], args[1:], timeout=300, encoding="utf-8", codec_errors="replace")

log = open(f"{Q}/log-{target_kind}.txt", "w")
p = qemu(); p.logfile_read = log
t0 = time.time()
p.expect("rc done"); p.expect("# ")
print(f"live booted in {time.time()-t0:.0f}s"); sys.stdout.flush()
p.sendline("sleep 2"); p.expect("# "); p.sendline("zigos-install")
p.expect(r"Install Zig OS on which disk\? \(number\) \[\d+\]: ")
listing = p.before
want = "8.0 GB"
num = None
for line in listing.splitlines():
    m = re.match(r"\s+(\d+)\) (\S+)\s+([\d.]+ GB)", line)
    if m and m.group(3) == want: num = m.group(1)
print("disk listing:\n" + listing); sys.stdout.flush()
p.sendline(num)
p.expect(r"Computer name \[zigos\]: "); p.sendline("my-pc")
p.expect(r"full name \(optional\): "); p.sendline("Anna Wolf")
p.expect(r"Login name \(lowercase\) \[anna\]: "); p.sendline("")
p.expect(r"Password \(Enter for none\): "); p.sendline(password)
if password:
    p.expect("Type it again: "); p.sendline(password)
p.expect(r"Swap file size.*\[0\]: "); p.sendline(swap)
p.expect("anything else cancels: "); p.sendline("ERASE")
i = p.expect(["Zig OS is installed", "Install failed"], timeout=900)
print(p.before[-3000:]); sys.stdout.flush()
if i != 0: sys.exit(1)
p.expect("# ")
print(f"install done at {time.time()-t0:.0f}s"); sys.stdout.flush()
if target_kind == "sd":
    for cmd in ["ls /dev", "cat /proc/partitions"]:
        p.sendline(cmd); p.expect("# "); print(p.before)
    p.terminate(force=True); print("SD INSTALL OK"); sys.exit(0)
p.sendline("reboot")
# Second boot: firmware should pick the "Zig OS" boot entry from the target disk.
if password:
    p.expect("Password: ", timeout=600); 
    p.sendline("wrong"); p.expect("Wrong password."); p.expect("Password: ")
    p.sendline(password)
p.expect(r"\$ |# ", timeout=600)
for cmd in ["cat /proc/cmdline", "hostname", "cat /etc/zigos/user", "mount", "free", "ls -l /usr/bin/zoo", "cat /etc/passwd", "zoo cat /etc/shadow"]:
    p.sendline(cmd)
    if cmd.startswith("zoo"):
        j = p.expect([r"\[y/N\] ", r"Password for anna: "])
        p.sendline("y" if j == 0 else password)
    p.expect(r"\$ |# ")
print(p.before)
p.sendline("poweroff")
try: p.expect(pexpect.EOF, timeout=60)
except Exception: p.terminate(force=True)
print("TEST OK")
