import pexpect, sys, os, shutil, re, subprocess, time
M=os.path.expanduser("~/qt/m7"); ISO="/mnt/project-files/zig-os/milestone-7/zigos.iso"
disk=f"{M}/target.img"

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
p.sendline("/mnt/t/zadmin zigos-install --update")
p.expect("anything else cancels: ", timeout=300); print(p.before)
p.sendline("UPDATE")
i=p.expect(["Zig OS is updated","Install failed"],timeout=3000)
print(p.before[-2500:]); print(f"update finished {time.time()-t0:.0f}s ok={i==0}")
p.terminate(force=True)
