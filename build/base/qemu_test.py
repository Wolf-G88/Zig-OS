"""Boot Zig OS in QEMU over serial, run a few commands, print the transcript."""
import subprocess, sys, time, os, select
kernel, initrd = sys.argv[1], sys.argv[2]
cmds = sys.argv[3:]
p = subprocess.Popen(["qemu-system-x86_64", "-m", "1024", "-smp", "2", "-cpu", "Nehalem", "-nographic", "-no-reboot",
    "-kernel", kernel, "-initrd", initrd, "-append", "console=ttyS0 quiet loglevel=3",
    "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0"],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
os.set_blocking(p.stdout.fileno(), False)
buf = b""; t0 = time.time()
def read_until(token, timeout):
    global buf
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([p.stdout], [], [], 0.2)
        if r:
            d = p.stdout.read() or b""
            buf += d; sys.stdout.write(d.decode(errors="replace")); sys.stdout.flush()
        if token in buf: buf = buf.split(token, 1)[1]; return True
    return False
ok = read_until(b"# ", 120)
print(f"\n[boot to prompt: {time.time()-t0:.1f}s, ok={ok}]")
for c in cmds:
    p.stdin.write(c.encode() + b"\n"); p.stdin.flush()
    read_until(b"# ", 20)
p.stdin.write(b"poweroff\n"); p.stdin.flush()
try: p.wait(20)
except subprocess.TimeoutExpired: p.kill(); print("[killed]")
read_until(b"\xff", 1)
print(f"\n[exit {p.returncode}]")
