import pexpect, sys, os, shutil, re, subprocess, time
M=os.path.expanduser("~/qt/m7"); ISO="/mnt/project-files/zig-os/milestone-7/zigos.iso"
disk=f"{M}/target.img"
if os.path.exists(disk): os.remove(disk)
subprocess.run(["truncate","-s","16G",disk],check=True)
subprocess.run(["sgdisk","-n","1:2048:+300M","-t","1:ef00","-c","1:EFI old","-n","2:0:0","-c","2:lubuntu",disk],check=True,stdout=subprocess.DEVNULL)
shutil.copy("/usr/share/OVMF/OVMF_VARS_4M.fd", f"{M}/vars.fd")
args=["-machine","q35","-m","4096","-smp","4","-cpu","Nehalem","-nographic",
 "-drive","if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd",
 "-drive",f"if=pflash,format=raw,file={M}/vars.fd","-device","qemu-xhci,id=xhci",
 "-drive",f"if=none,id=iso,format=raw,readonly=on,file={ISO}","-device","usb-storage,bus=xhci.0,drive=iso",
 "-drive",f"if=none,id=tools,format=raw,file={M}/tools.img","-device","usb-storage,bus=xhci.0,drive=tools",
 "-drive",f"if=none,id=tgt,format=raw,file={disk}","-device","usb-storage,bus=xhci.0,drive=tgt",
 "-kernel",f"{M}/live.efi","-append","console=ttyS0"]
p=pexpect.spawn("qemu-system-x86_64",args,timeout=600,encoding="utf-8",codec_errors="replace")
p.logfile_read=open(f"{M}/log1.txt","w")
t0=time.time()
p.expect("# ",timeout=600); time.sleep(15)
def sh(c, t=120):
    p.sendline(c + ' ; echo __DO""NE__'); p.expect("__DONE__",timeout=t); out=p.before; time.sleep(0.5); return out
parts=sh("cat /proc/partitions")
dev=[l.split()[-1] for l in parts.splitlines() if len(l.split())==4 and l.split()[2]=="4096"][0]
print("tools dev", dev)
print(sh("mkdir -p /mnt/t"), sh(f"mount -t vfat /dev/{dev} /mnt/t"), sh("mount"), sh("free"))
p.sendline(os.environ.get("INSTALLER","zigos-install"))
p.expect(r"Install Zig OS on which disk\? \(number\) \[\d+\]: ")
num=None
for line in p.before.splitlines():
    m=re.match(r"\s+(\d+)\) (\S+)\s+([\d.]+ GB)",line)
    if m and m.group(3).startswith("16."): num=m.group(1)
print(p.before); p.sendline(num)
p.expect(r"Computer name \[zigos\]: "); p.sendline("my-pc")
p.expect(r"full name \(optional\): "); p.sendline("Anna")
p.expect(r"Login name \(lowercase\) \[anna\]: "); p.sendline("")
p.expect(r"Password \(Enter for none\): "); p.sendline("")
p.expect(r"Swap file size.*\[0\]: "); p.sendline("0")
p.expect("anything else cancels: "); p.sendline("ERASE")
i=p.expect(["Zig OS is installed","Install failed"],timeout=3000)
print(p.before[-1500:]); print(f"install finished {time.time()-t0:.0f}s ok={i==0}")
p.expect("# "); p.sendline("poweroff")
try: p.expect(pexpect.EOF,timeout=60)
except Exception: p.terminate(force=True)
