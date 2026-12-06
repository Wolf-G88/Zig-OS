# Copy the boot-critical modules (+ their dependencies) for the initramfs.
import os, re, shutil, sys
full, dst = sys.argv[1], sys.argv[2]   # .../lib/modules/VER
pre = ['kernel/drivers/usb/storage/','kernel/drivers/usb/host/','kernel/drivers/ata/','kernel/drivers/nvme/',
  'kernel/drivers/mmc/','kernel/drivers/memstick/','kernel/drivers/hid/','kernel/fs/isofs/','kernel/fs/exfat/',
  'kernel/fs/ntfs3/','kernel/fs/nls/','kernel/drivers/cdrom/','kernel/drivers/scsi/sr_mod','kernel/drivers/scsi/virtio_scsi',
  'kernel/drivers/block/virtio_blk','kernel/drivers/misc/cardreader/','kernel/drivers/input/serio/','kernel/drivers/input/keyboard/',
  'kernel/drivers/usb/common/','kernel/drivers/usb/core/','kernel/drivers/scsi/scsi_mod','kernel/drivers/scsi/sd_mod',
  'kernel/drivers/pinctrl/intel/','kernel/drivers/mfd/intel-lpss','kernel/drivers/i2c/busses/i2c-designware']
dep = {}
for line in open(os.path.join(full, 'modules.dep')):
    k, _, v = line.partition(':')
    dep[k] = v.split()
want = set()
def add(m):
    if m in want: return
    want.add(m)
    for d in dep.get(m, []): add(d)
for m in dep:
    if any(m.startswith(p) for p in pre): add(m)
for m in want:
    os.makedirs(os.path.dirname(os.path.join(dst, m)), exist_ok=True)
    shutil.copy2(os.path.join(full, m), os.path.join(dst, m))
for f in ['modules.builtin', 'modules.builtin.modinfo', 'modules.order']:
    shutil.copy2(os.path.join(full, f), os.path.join(dst, f))
print('initrd modules:', len(want))
