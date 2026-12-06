"""QEMU test driver for the universal ISO: serial shell, QMP screenshots and mouse clicks.
usage: qtest.py MODE ISO SCRIPT   MODE = uefi | bios | bios-direct (kernel/initrd from ISO + serial)
SCRIPT lines:  sh CMD | wait SECS | shot NAME | click X Y [right] | expect TEXT | key KEY
"""
import json, os, select, socket, subprocess, sys, time
mode, iso, script = sys.argv[1], sys.argv[2], sys.argv[3]
outdir = os.environ.get('OUT', '/tmp/qshots'); os.makedirs(outdir, exist_ok=True)
W, H = int(os.environ.get('W', 1920)), int(os.environ.get('H', 1080))
qmp_path = '/tmp/qmp.sock'
if os.path.exists(qmp_path): os.unlink(qmp_path)
args = ['qemu-system-x86_64', '-m', os.environ.get('MEM', '2048'), '-smp', os.environ.get('SMP', '4'), '-cpu', 'max', '-machine', 'q35',
        '-qmp', f'unix:{qmp_path},server,nowait', '-serial', 'stdio', '-display', 'none',
        '-device', 'qemu-xhci,id=xhci'] + ([] if iso == 'none' else ['-drive', f'if=none,id=stick,format=raw,file={iso},readonly=on',
        '-device', 'usb-storage,bus=xhci.0,drive=stick']) + ['-device', 'usb-tablet,bus=xhci.0', '-device', 'usb-kbd,bus=xhci.0',
        '-audiodev', 'none,id=snd0', '-device', 'intel-hda', '-device', 'hda-duplex,audiodev=snd0', '-netdev', 'user,id=n0', '-device', 'e1000e,netdev=n0',
        ] + (['-vga', 'none', '-device', f'virtio-vga,xres={W},yres={H}'] if os.environ.get('VGA') == 'virtio' else ['-vga', 'std', '-global', f'VGA.xres={W}', '-global', f'VGA.yres={H}'])
if mode in ('uefi', 'uefi-direct'):
    import shutil
    vf = os.environ.get('VARS') or '/tmp/vars.fd'
    if not os.environ.get('VARS'): shutil.copy('/usr/share/OVMF/OVMF_VARS_4M.fd', vf)
    args += ['-drive', 'if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd', '-drive', f'if=pflash,format=raw,file={vf}']
elif mode == 'sb':
    import shutil
    shutil.copy('/usr/share/OVMF/OVMF_VARS_4M.ms.fd', '/tmp/vars.fd')
    args[args.index('q35')] = 'q35,smm=on'
    args += ['-global', 'driver=cfi.pflash01,property=secure,value=on',
             '-drive', 'if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd', '-drive', 'if=pflash,format=raw,unit=1,file=/tmp/vars.fd']
if mode in ('bios-direct', 'uefi-direct'):
    d = os.environ['BOOTDIR']
    args += ['-kernel', f'{d}/vmlinuz', '-initrd', f'{d}/initrd.zst', '-append', os.environ['CMDLINE'] + ' console=tty0 console=ttyS0']
args += os.environ.get('QEXTRA', '').split()
p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
os.set_blocking(p.stdout.fileno(), False)
log = open(f'{outdir}/serial.log', 'wb')
buf = b''
def pump(t=0.2):
    global buf
    r, _, _ = select.select([p.stdout], [], [], t)
    if r:
        d = p.stdout.read() or b''
        buf += d; log.write(d); log.flush()
def read_until(tok, timeout):
    global buf
    end = time.time() + timeout
    while time.time() < end:
        pump()
        if tok in buf:
            i = buf.index(tok); out = buf[:i]; buf = buf[i + len(tok):]; return out
    return None
for _ in range(50):
    if os.path.exists(qmp_path): break
    time.sleep(0.2)
time.sleep(0.5)
q = socket.socket(socket.AF_UNIX); q.connect(qmp_path); qf = q.makefile('rwb')
def qmp(cmd, **a):
    qf.write(json.dumps({'execute': cmd, 'arguments': a}).encode() + b'\n'); qf.flush()
    while True:
        r = json.loads(qf.readline())
        if 'return' in r or 'error' in r: return r
qf.readline(); qmp('qmp_capabilities')
def move(x, y):
    qmp('input-send-event', events=[{'type': 'abs', 'data': {'axis': 'x', 'value': int(x * 32767 / W)}},
                                    {'type': 'abs', 'data': {'axis': 'y', 'value': int(y * 32767 / H)}}])
def click(x, y, btn='left'):
    move(x, y); time.sleep(0.3)
    for down in (True, False):
        qmp('input-send-event', events=[{'type': 'btn', 'data': {'down': down, 'button': btn}}]); time.sleep(0.15)
t0 = time.time()
for line in open(script):
    line = line.strip()
    if not line or line.startswith('#'): continue
    op, _, rest = line.partition(' ')
    print(f'[{time.time()-t0:6.1f}s] {line}', flush=True)
    if op == 'wait':
        end = time.time() + float(rest)
        while time.time() < end: pump()
    elif op == 'prompt':
        ok = read_until(b'# ', float(rest or 120)); print('  prompt:', ok is not None)
    elif op == 'sh':
        buf = b''; p.stdin.write(rest.encode() + b'; echo __E""ND__\n'); p.stdin.flush()
        out = read_until(b'__END__', 90)
        print((out or b'<timeout>').decode(errors='replace'))
    elif op == 'type':
        p.stdin.write(rest.replace('<empty>', '').encode() + b'\n'); p.stdin.flush()
    elif op == 'shot':
        f = f'{outdir}/{rest}.ppm'; qmp('screendump', filename=f)
        time.sleep(0.5); subprocess.run(['convert', f, f'{outdir}/{rest}.png']); os.unlink(f)
    elif op == 'click':
        a = rest.split(); click(int(a[0]), int(a[1]), 'right' if len(a) > 2 else 'left')
    elif op == 'move':
        a = rest.split(); move(int(a[0]), int(a[1]))
    elif op == 'key':
        qmp('send-key', keys=[{'type': 'qcode', 'data': k} for k in rest.split('+')])
    elif op == 'qmp':
        j = json.loads(rest); print('  ', qmp(j['execute'], **j.get('arguments', {})))
    elif op == 'expect':
        ok = read_until(rest.encode(), 120); print('  found' if ok is not None else '  NOT FOUND')
qmp('quit')
try: p.wait(10)
except Exception: p.kill()
print(f'[done {time.time()-t0:.1f}s]')
