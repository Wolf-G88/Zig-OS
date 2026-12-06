#!/bin/bash
# Boot the test install (vm.img as the internal disk via USB, stick.img as a USB stick).
cd /root
rm -f /tmp/qmp.sock
nohup qemu-system-x86_64 -machine q35 -cpu max -smp 4 -m 4096 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=/root/vm_vars.fd \
  -device qemu-xhci,id=xhci \
  -drive if=none,id=disk,format=raw,file=/root/vm.img -device usb-storage,bus=xhci.0,drive=disk,bootindex=1 \
  -drive if=none,id=stick,format=raw,file=/root/stick.img -device usb-storage,bus=xhci.0,drive=stick,removable=on \
  -device usb-tablet,bus=xhci.0 -device usb-kbd,bus=xhci.0 \
  -vga std -display none -qmp unix:/tmp/qmp.sock,server,nowait -serial file:/tmp/serial.log > /tmp/qemu.log 2>&1 &
