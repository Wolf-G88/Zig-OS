#!/bin/sh
# Build the full desktop image: kernel with out/rootfs built in, packed as out/zigos.iso.
#   EXTRA_CONFIG=path  extra kernel fragment (e.g. config/zigos-qemu-test.config)
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
KSRC=${KSRC:-$ROOT/kernel/linux-source-6.8.0}
OUT=$ROOT/out
export PATH=$HOME/zigos/dl/zig/ziglang:$PATH
(cd "$ROOT/zigbox" && zig build --release=small)
"$ROOT/zdesk/build.sh"
FRAGS="$ROOT/config/zigos-base.config $(ls /mnt/project-files/zig-os/*/kernel-*.config 2>/dev/null) $EXTRA_CONFIG"
# 1) kernel for installed systems (no initramfs, firmware built in), copied into the image
if [ -f /mnt/project-files/zig-os/installer/zigos-disk.config ] && [ -z "$SKIP_DISK" ]; then
  sed "s|\$ROOT|$ROOT|g" /mnt/project-files/zig-os/installer/zigos-disk.config > "$OUT/zigos-disk.config"
  (cd "$KSRC" && make -s tinyconfig && scripts/kconfig/merge_config.sh -m .config $FRAGS "$OUT/zigos-disk.config" >/dev/null &&
   make -s olddefconfig && make -j"$(nproc)" bzImage >/dev/null && cp arch/x86/boot/bzImage "$OUT/zigos-disk.efi")
  ls -l "$OUT/zigos-disk.efi"
fi
"$ROOT/scripts/mkroot.sh"
# Split: big read-only parts go on the stick as squashfs, the initramfs keeps only the base.
R=$OUT/rootfs; I=$OUT/initrd; M=$OUT/iso/zigos
rm -rf "$I" "$OUT/iso"; mkdir -p "$M"
mksquashfs "$R/usr" "$M/usr.sqfs" -comp zstd -Xcompression-level 19 -b 256K -no-progress -quiet -all-root
mv "$R/opt/firefox.sqfs" "$R/opt/webkit.sqfs" "$M/"
# cp -a keeps symlinks exactly (a tar pipe here turned absolute links such as /init and
# /etc/fonts/conf.d/* into plain files)
mkdir -p "$I"; for e in "$R"/* "$R"/.[!.]*; do [ -e "$e" ] || [ -L "$e" ] || continue; [ "$(basename "$e")" = usr ] || cp -a "$e" "$I/"; done
mkdir -p "$I/usr/lib"; cp -a "$R/usr/lib/firmware" "$I/usr/lib/"
du -sh "$I" "$M"/*
printf 'dir /dev 0755 0 0\nnod /dev/console 0600 0 0 c 5 1\nnod /dev/null 0666 0 0 c 1 3\n' > "$OUT/devnodes.list"
cat > "$OUT/zigos-efi.config" <<EOF
CONFIG_INITRAMFS_SOURCE="$OUT/initrd $OUT/devnodes.list"
CONFIG_INITRAMFS_ROOT_UID=0
CONFIG_INITRAMFS_ROOT_GID=0
CONFIG_INITRAMFS_COMPRESSION_ZSTD=y
CONFIG_CMDLINE_BOOL=y
CONFIG_CMDLINE="console=tty0 loglevel=3 quiet net.ifnames=0"
EOF
cd "$KSRC"
make -s tinyconfig
scripts/kconfig/merge_config.sh -m .config $FRAGS "$OUT/zigos-efi.config" >/dev/null
make -s olddefconfig
make -j"$(nproc)" bzImage
cp arch/x86/boot/bzImage "$OUT/zigos.efi"
cd "$ROOT"
mkdir -p "$OUT/iso/EFI/BOOT"
cp "$OUT/zigos.efi" "$OUT/iso/EFI/BOOT/BOOTX64.EFI"
size_kb=$(( $(stat -c %s "$OUT/zigos.efi") / 1024 + 2048 ))
rm -f "$OUT/efiboot.img"
mkfs.vfat -C -n ZIGOS "$OUT/efiboot.img" "$size_kb" >/dev/null
mmd -i "$OUT/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "$OUT/efiboot.img" "$OUT/zigos.efi" ::/EFI/BOOT/BOOTX64.EFI
rm -f "$OUT/zigos.iso"
xorriso -as mkisofs -iso-level 3 -full-iso9660-filenames -volid ZIGOS \
  -appended_part_as_gpt \
  -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$OUT/efiboot.img" \
  -e --interval:appended_partition_2:all:: -no-emul-boot \
  -output "$OUT/zigos.iso" "$OUT/iso" 2>/dev/null
ls -l "$OUT/zigos.efi" "$OUT/zigos.iso"
