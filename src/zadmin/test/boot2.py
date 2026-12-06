import pexpect, os, time
M=os.path.expanduser("~/qt/m5")
args=["-machine","q35","-m","4096","-smp","4","-cpu","Nehalem","-nographic",
 "-drive","if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd",
 "-drive",f"if=pflash,format=raw,file={M}/vars.fd","-device","qemu-xhci,id=xhci",
 "-drive",f"if=none,id=tgt,format=raw,file={M}/target.img","-device","usb-storage,bus=xhci.0,drive=tgt",
 "-kernel",f"{M}/disk.efi","-append","console=ttyS0 root=PARTLABEL=zigos-root",
 "-monitor","unix:/tmp/m5mon,server,nowait","-vga","std"]
p=pexpect.spawn("qemu-system-x86_64",args,timeout=300,encoding="utf-8",codec_errors="replace")
p.logfile_read=open(f"{M}/log2.txt","w")
p.expect("# "); time.sleep(40); p.sendline(""); p.expect("# ")
for c in ["hostname","id","mount","free","ls /opt/firefox","ps"]:
    p.sendline(c); p.expect("# "); print(p.before)
import socket;s=socket.socket(socket.AF_UNIX);s.connect('/tmp/m5mon');s.send(b'screendump /root/qt/m5/boot2.ppm\n');time.sleep(3)
p.terminate(force=True)
