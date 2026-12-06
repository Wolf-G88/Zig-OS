p = '/root/zigos/universal/scripts/build-universal.sh'
s = open(p).read()
a = s.index('# UEFI: small GRUB'); b = s.index('# legacy BIOS')
head = s[:a] + '''# UEFI: Ubuntu's signed shim + signed GRUB (CD build) + Ubuntu's signed kernel, laid out like
# Ubuntu's own ISO, so it starts with Secure Boot ON (most Acer/HP/Dell laptops ship with it on)
# and through Ventoy. GRUB reads /boot/grub/grub.cfg from the ISO.
SB=$Z/dl/sb/x/usr/lib
mkdir -p "$I/EFI/BOOT" "$I/boot/grub" "$I/.disk"
cp "$SB/shim/shimx64.efi.dualsigned" "$I/EFI/BOOT/BOOTX64.EFI"
cp "$SB/shim/mmx64.efi" "$I/EFI/BOOT/mmx64.efi"
cp "$SB/grub/x86_64-efi-signed/gcdx64.efi.signed" "$I/EFI/BOOT/grubx64.efi"
echo "Zig OS universal" > "$I/.disk/info"
cat > "$I/boot/grub/grub.cfg" <<EOF
search --no-floppy --set=root --file /zigos/usr.sqfs
set timeout=0
menuentry "Zig OS" {
  linux /boot/vmlinuz $CMDLINE
  initrd /boot/initrd.zst
}
EOF
'''
rest = s[b:]
# efiboot.img now carries the three EFI files instead of one big one
old_img = rest[rest.index('size_kb='):rest.index('xorriso -as mkisofs')]
new_img = '''rm -f "$B/efiboot.img"
mkfs.vfat -C -n ZIGOS "$B/efiboot.img" 8192 >/dev/null
mmd -i "$B/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "$B/efiboot.img" "$I/EFI/BOOT/BOOTX64.EFI" "$I/EFI/BOOT/grubx64.efi" "$I/EFI/BOOT/mmx64.efi" ::/EFI/BOOT/
'''
rest = rest.replace(old_img, new_img)
rest = rest.replace('du -sh "$I"/zigos/* "$I/boot/"* "$B/zigos.efi"', 'du -sh "$I"/zigos/* "$I/boot/"* "$I/EFI/BOOT/"*')
open(p, 'w').write(head + rest)
