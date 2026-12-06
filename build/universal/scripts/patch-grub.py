p = '/root/zigos/universal/scripts/build-universal.sh'
s = open(p).read()
a = s.index('ukify build'); b = s.index('# legacy BIOS')
s = s[:a] + '''# UEFI: small GRUB (a few MB) that loads the same kernel + initramfs from the ISO filesystem,
# like distro ISOs do. Ventoy and picky firmware handle this better than a 23 MB all-in-one EFI file.
printf 'search --no-floppy --set=root --file /zigos/usr.sqfs\\nset timeout=0\\nlinux /boot/vmlinuz %s\\ninitrd /boot/initrd.zst\\nboot\\n' "$CMDLINE" > "$B/grub-embed.cfg"
grub-mkstandalone -O x86_64-efi -o "$B/zigos.efi" --modules="part_gpt part_msdos iso9660 fat search search_fs_file linux normal configfile echo efi_gop efi_uga all_video" \\
  --locales= --fonts= --themes= "boot/grub/grub.cfg=$B/grub-embed.cfg"
cp "$B/zigos.efi" "$I/EFI/BOOT/BOOTX64.EFI"
''' + s[b:]
a = s.index('cp "$B/efiboot.img" "$I/boot/efiboot.img"'); b = s.index('  -output "$B/zigos-universal.iso"')
s = s[:a] + '''xorriso -as mkisofs -iso-level 3 -full-iso9660-filenames -volid ZIGOS \\
  -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \\
  -b boot/isolinux/isolinux.bin -c boot/isolinux/boot.cat -no-emul-boot -boot-load-size 4 -boot-info-table \\
  -eltorito-alt-boot -e --interval:appended_partition_2:all:: -no-emul-boot -isohybrid-gpt-basdat \\
  -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$B/efiboot.img" \\
''' + s[b:]
open(p, 'w').write(s)
