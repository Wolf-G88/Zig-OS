#!/bin/bash
# Zig OS universal edition: milestone-8 userland + App Store patch + Ubuntu HWE 7.0 kernel with
# all common drivers as modules (autoloaded) + bundled Wi-Fi/graphics/audio firmware.
# Boots UEFI (systemd-stub UKI) and legacy BIOS (isolinux), hybrid ISO for USB/Ventoy.
# Inputs (see NOTES.md for how each was made):
#   ~/zigos/m8/root      initramfs tree from milestone-8 BOOTX64.EFI   ~/zigos/m8/usr  its usr.sqfs
#   ~/zigos/m8/iso       milestone-8 ISO contents (firefox/webkit sqfs)
#   ~/zigos/as/patch     App Store .zpatch contents
#   ~/zigos/dl/kx        extracted linux-image/modules 7.0.0-44-generic
#   ~/zigos/universal/{mods,fw,art}  trimmed modules, picked firmware, converted art
set -e
V=7.0.0-44-generic
Z=$HOME/zigos
U=$Z/universal
B=$U/build
export PATH=$Z/dl/zig/ziglang:$PATH
VERSION=${ZIGOS_VERSION:-universal 1}
rm -rf "$B"; mkdir -p "$B"
R=$B/initrd; US=$B/usr
cp -a "$Z/m8/root" "$R"
cp -a "$Z/m8/usr" "$US"

# App Store + Bluetooth + touchpad patch
cp -a "$Z/as/patch/files/etc/." "$R/etc/"
cp -a "$Z/as/patch/files/usr/." "$US/"
rm -f "$US/bin/zdesk.new"
mkdir -p "$R/var/lib/flatpak" "$R/var/tmp" "$R/var/lib/zigos/firmware"

# zigbox with the module loader
(cd "$Z/zigbox" && zig build --release=small)
cp "$Z/zigbox/zig-out/bin/zigbox" "$R/bin/zigbox"
for a in coldplug lsmod modprobe rmmod netwatch; do ln -sfn zigbox "$R/bin/$a"; done
mkdir -p "$R/sbin"; for a in modprobe rmmod; do ln -sfn /bin/zigbox "$R/sbin/$a"; done

# desktop + drivers helper
(cd "$Z/zd/zdesk" && sh build.sh)
cp "$Z/zd/out/zdesk" "$US/bin/zdesk"
# Settings app (GTK3) + its art
(cd "$Z/zsettings" && zig build --release=safe)
cp "$Z/zsettings/zig-out/bin/zsettings" "$US/bin/zsettings"
mkdir -p "$US/share/zigos/settings" "$US/share/zigos/wallpapers"
cp "$U/art/settings-background.jpg" "$US/share/zigos/settings/background.png"
cp "$U/art/wallpaper-wolf.jpg" "$US/share/zigos/wallpapers/Zig OS wolf.jpg"
# time zones + fonts (Office-compatible Carlito/Caladea, emoji, Noto for other scripts)
X=$Z/dl/extra/x
rm -rf "$US/share/zoneinfo"; cp -a "$X/usr/share/zoneinfo" "$US/share/zoneinfo"; rm -f "$US/share/zoneinfo/localtime"
mkdir -p "$US/share/fonts/truetype/crosextra" "$US/share/fonts/truetype/noto"
cp "$X"/usr/share/fonts/truetype/crosextra/*.ttf "$US/share/fonts/truetype/crosextra/"
cp "$X/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf" "$US/share/fonts/truetype/noto/"
for f in Sans Serif SansArabic SansHebrew SansDevanagari SansBengali SansThai SansTamil SansTelugu SansKannada SansMalayalam \
         SansGujarati SansGurmukhi SansArmenian SansGeorgian SansEthiopic SansKhmer SansLao SansSinhala SansMyanmar SansMono; do
  for w in Regular Bold; do [ -f "$X/usr/share/fonts/truetype/noto/Noto$f-$w.ttf" ] && cp "$X/usr/share/fonts/truetype/noto/Noto$f-$w.ttf" "$US/share/fonts/truetype/noto/"; done
done
# Camera app (GStreamer: v4l2 + jpeg plugins added) and the online updater
(cd "$Z/zcamera" && zig build --release=safe)
cp "$Z/zcamera/zig-out/bin/zcamera" "$US/bin/zcamera"
cp "$X/usr/lib/x86_64-linux-gnu/gstreamer-1.0/libgstvideo4linux2.so" "$X/usr/lib/x86_64-linux-gnu/gstreamer-1.0/libgstjpeg.so" "$US/lib/x86_64-linux-gnu/gstreamer-1.0/"
# Audio/video decoders: AAC, MP3, FLAC, AC-3/E-AC-3, H.264, HEVC (+ Opus/Vorbis/VP8/VP9) for
# Firefox (libavcodec) and ZWeb/GStreamer (gst-libav); see ~/zigos/codecs/BUILD.txt
cp -a "$Z"/codecs/lib/*.so.* "$US/lib/x86_64-linux-gnu/"
cp "$Z/codecs/gst/libgstlibav.so" "$US/lib/x86_64-linux-gnu/gstreamer-1.0/"
(cd "$Z/zupdate" && zig build-exe src/main.zig -O ReleaseSmall -target x86_64-linux-musl -femit-bin=zigos-update)
cp "$Z/zupdate/zigos-update" "$US/bin/zigos-update"
(cd "$Z/drivers" && zig build-exe src/main.zig -femit-bin=out/zigos-drivers -target x86_64-linux-gnu.2.39 -O ReleaseSafe \
   -lc -lcurl-gnutls -I/usr/include -I/usr/include/x86_64-linux-gnu -L/usr/lib/x86_64-linux-gnu)
cp "$Z/drivers/out/zigos-drivers" "$US/bin/zigos-drivers"
cp /usr/share/misc/pci.ids "$US/share/zigos/pci.ids"
# ALSA UCM profiles (SOF / HDA-DSP laptops need them for PipeWire outputs)
rm -rf "$US/share/alsa/ucm2"; cp -a $Z/dl/ucm/x/usr/share/alsa/ucm2 "$US/share/alsa/"

# wired network: ask for an address on the first Ethernet port once drivers are loaded
sed -i 's|^udevadm settle --timeout=8$|udevadm settle --timeout=8\nnetwatch > /var/log/netwatch.log 2>\&1 \&|' "$US/bin/zdesk-session"
grep -q 'netwatch' "$US/bin/zdesk-session"
sed -i 's|^netwatch > /var/log/netwatch.log 2>\&1 \&$|&\nzigos-update watch > /var/log/zigos-update.log 2>\&1 \&|' "$US/bin/zdesk-session"
grep -q 'zigos-update watch' "$US/bin/zdesk-session"
# installer/updater with BIOS + UEFI (systemd-boot) support; the Stream-only disk kernel is not used
(cd "$Z/zadmin/src" && zig build --release=small)
cp "$Z/zadmin/src/zig-out/bin/zadmin" "$US/sbin/zadmin"
install -m 4755 "$Z/zadmin/src/zig-out/bin/zoo" "$US/bin/zoo"
rm -f "$US/lib/zigos/zigos-disk.efi"
SBL=$Z/dl/sb/x/usr/lib
cp "$SBL/shim/shimx64.efi.dualsigned" "$US/lib/zigos/shimx64.efi"; cp "$SBL/shim/mmx64.efi" "$US/lib/zigos/"
cp "$SBL/grub/x86_64-efi-signed/grubx64.efi.signed" "$US/lib/zigos/grubx64.efi"
cp /usr/bin/extlinux "$US/bin/extlinux"
mkdir -p "$US/lib/syslinux/mbr"; cp /usr/lib/syslinux/mbr/gptmbr.bin "$US/lib/syslinux/mbr/"
# module blacklists (Ubuntu's kmod set + ours), honoured by udev when it loads drivers
mkdir -p "$R/etc/modprobe.d"; cp /etc/modprobe.d/*.conf "$R/etc/modprobe.d/"
printf 'blacklist pcspkr\nblacklist vga16fb\nblacklist parport_pc\nblacklist ppdev\n' > "$R/etc/modprobe.d/zigos.conf"
# art
cp "$U/art/wallpaper.bgra" "$US/share/zigos/wallpaper.bgra"
mkdir -p "$US/share/zigos/icons"
for i in computer trash-empty trash-full; do cp "$U/art/$i.bgra" "$US/share/zigos/icons/"; done

# kernel modules: all of them in /usr, the boot-critical ones also in the initramfs
(cd "$U/tools" && zig build --release=safe)
ZBUILD=$U/tools/zig-out/bin/zbuild
[ -f /tmp/kx.dep ] && "$ZBUILD" fix-mod-deps "$Z/dl/kx/lib/modules/$V" "$U/mods/usr/lib/modules/$V" /tmp/kx.dep | tail -1
cp -a "$U/mods/usr/lib/modules" "$US/lib/"
mkdir -p "$R/usr/lib/modules/$V"
"$ZBUILD" initrd-mods "$U/mods/usr/lib/modules/$V" "$R/usr/lib/modules/$V"
depmod -b "$R/usr" "$V"
# firmware (Stream files from m8 stay; the picked set is added)
cp -a "$U/fw/usr/lib/firmware/." "$US/lib/firmware/"
cp -a "$R/usr/lib/firmware/." "$US/lib/firmware/"
# store modules + firmware uncompressed: squashfs compresses them better as a whole (~20 MB less)
find "$US/lib/modules" "$US/lib/firmware" -name '*.zst' -type f -print0 | xargs -0 -P"$(nproc)" -n200 zstd -d -q -f --rm
find "$US/lib/firmware" -name '*.zst' -type l | while read -r l; do t=$(readlink "$l"); ln -sfn "${t%.zst}" "${l%.zst}"; rm -f "$l"; done
depmod -b "$US" "$V"

# boot: load drivers for the boot stick before looking for it is done inside zigos-media
echo "Zig OS $VERSION ($(date -u +%F))" > "$R/etc/zigos/version"
echo universal > "$R/etc/zigos/edition"
# online updates: GitHub releases tagged vYYYY.MM.DD[-N]
echo "${ZIGOS_TAG:-v$(date -u +%Y.%m.%d)}" > "$R/etc/zigos/release-tag"
echo "https://api.github.com/repos/Wolf-G88/Zig-OS/releases/latest" > "$R/etc/zigos/update-url"
# ties the initramfs to its own ISO (a Ventoy stick may hold older Zig OS ISOs too)
BUILD_ID="$(date -u +%Y%m%d%H%M%S)-$(head -c6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
echo "$BUILD_ID" > "$R/etc/zigos/build-id"

# ---- pack
I=$B/iso; mkdir -p "$I/zigos" "$I/EFI/BOOT" "$I/boot/isolinux"
echo "$BUILD_ID" > "$I/zigos/build-id"
# GTK: Noto Sans UI font; minimize/maximize/close buttons on app title bars
G=$R/etc/gtk-3.0/settings.ini
grep -q gtk-font-name "$G" || echo "gtk-font-name = Noto Sans 10" >> "$G"
grep -q gtk-decoration-layout "$G" || echo "gtk-decoration-layout = menu:minimize,close" >> "$G"
# Wolf: Minimize + Close only (double-click the title bar to maximize)
sed -i "s/^gtk-decoration-layout.*/gtk-decoration-layout = menu:minimize,close/" "$G"
# GTK apps on Wayland take the title-bar buttons from the desktop portal (gsettings
# org.gnome.desktop.wm.preferences button-layout, default 'appmenu:close'), not settings.ini
SC=$US/share/glib-2.0/schemas
printf "[org.gnome.desktop.wm.preferences]\nbutton-layout='appmenu:minimize,close'\n" > "$SC/90_zigos.gschema.override"
glib-compile-schemas "$SC"
# font cache for the new font set (else every app rescans the fonts on first start)
FC=$B/fcroot; rm -rf "$FC"; mkdir -p "$FC"; ln -s "$R/etc" "$FC/etc"; ln -s "$US" "$FC/usr"; ln -s "$R/var" "$FC/var"
rm -rf "$R/var/cache/fontconfig"/*; fc-cache -f -y "$FC" >/dev/null 2>&1 || echo "fc-cache failed"; rm -rf "$FC"
mksquashfs "$US" "$I/zigos/usr.sqfs" -comp ${SQ_COMP:-zstd -Xcompression-level 19} -b 1M -no-progress -quiet -all-root
cp "$Z/m8/iso/zigos/firefox.sqfs" "$Z/m8/iso/zigos/webkit.sqfs" "$I/zigos/"
printf 'dir /dev 0755 0 0\nnod /dev/console 0600 0 0 c 5 1\nnod /dev/null 0666 0 0 c 1 3\n' > "$B/devnodes.list"
(cd "$R" && find . | LC_ALL=C sort | cpio -o -H newc --quiet -R 0:0) > "$B/initrd.cpio"
zstd -q -19 -T0 "$B/initrd.cpio" -o "$B/initrd.zst"
CMDLINE="console=tty0 loglevel=3 quiet net.ifnames=0 firmware_class.path=/var/lib/zigos/firmware ${EXTRA_CMDLINE}"
cp "$Z/dl/kx/boot/vmlinuz-$V" "$I/boot/vmlinuz"
cp "$B/initrd.zst" "$I/boot/initrd.zst"
# UEFI: Ubuntu's signed shim + signed GRUB (CD build) + Ubuntu's signed kernel, laid out like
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
# legacy BIOS
cp /usr/lib/ISOLINUX/isolinux.bin /usr/lib/syslinux/modules/bios/ldlinux.c32 "$I/boot/isolinux/"
cat > "$I/boot/isolinux/isolinux.cfg" <<EOF
DEFAULT zigos
PROMPT 0
TIMEOUT 0
LABEL zigos
  KERNEL /boot/vmlinuz
  INITRD /boot/initrd.zst
  APPEND $CMDLINE
EOF
rm -f "$B/efiboot.img"
mkfs.vfat -C -n ZIGOS "$B/efiboot.img" 8192 >/dev/null
mmd -i "$B/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "$B/efiboot.img" "$I/EFI/BOOT/BOOTX64.EFI" "$I/EFI/BOOT/grubx64.efi" "$I/EFI/BOOT/mmx64.efi" ::/EFI/BOOT/
xorriso -as mkisofs -iso-level 3 -full-iso9660-filenames -volid ZIGOS \
  -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \
  -b boot/isolinux/isolinux.bin -c boot/isolinux/boot.cat -no-emul-boot -boot-load-size 4 -boot-info-table \
  -eltorito-alt-boot -e --interval:appended_partition_2:all:: -no-emul-boot -isohybrid-gpt-basdat \
  -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$B/efiboot.img" \
  -output "$B/zigos-universal.iso" "$I" 2>&1 | grep -iE 'error|fail' || true
du -sh "$I"/zigos/* "$I/boot/"* "$I/EFI/BOOT/"*
ls -l "$B/zigos-universal.iso"
