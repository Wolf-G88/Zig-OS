#!/bin/bash
# Zig OS Universal (V1.1 and later): rebuild the release ISO from the universal-8 ISO (the older build inputs
# are gone, so this keeps universal 8's kernel, firmware, Firefox and WebKit images and replaces
# the Zig programs, adds firmware, icons and boot-critical drivers).
#
#   remaster.sh UNIVERSAL8.iso OUT.iso      (a later release ISO works as the first one too)
#
# Needs: zig 0.15.2 on PATH, xorriso, squashfs-tools, zstd, cpio, mtools, dosfstools, kmod,
# isolinux, syslinux-common, libgtk-3-bin (gtk-update-icon-cache), and the -dev packages listed in
# docs/BUILDING.md for the GTK/wlroots programs. Ubuntu packages are fetched with apt-get download.
set -euo pipefail
IN=$(realpath "$1"); OUT=$(realpath -m "$2")
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
S=$REPO/src
V=7.0.0-44-generic
B=${ZIGOS_BUILD_DIR:-$HOME/zigos-remaster}
DL=$B/dl
VERSION=${ZIGOS_VERSION:-Universal V1.6}
TAG=${ZIGOS_TAG:-v1.6}
rm -rf "$B/iso" "$B/initrd" "$B/usr" "$B/fw" "$B/pkg"; mkdir -p "$B" "$DL" "$(dirname "$OUT")"

echo "== unpack $IN"
xorriso -osirrox on -indev "$IN" -extract / "$B/iso" 2>/dev/null
chmod -R u+w "$B/iso"
mkdir "$B/initrd"; (cd "$B/initrd" && zstd -dc "$B/iso/boot/initrd.zst" | cpio -idm --quiet)
unsquashfs -q -d "$B/usr" "$B/iso/zigos/usr.sqfs" >/dev/null
R=$B/initrd; US=$B/usr

echo "== build the Zig programs"
(cd "$S/zigbox" && zig build --release=small)
(cd "$S/zdesk" && sh build.sh)
(cd "$S/zfiles" && zig build --release=safe)
(cd "$S/zsettings" && zig build --release=safe)
(cd "$S/zadmin" && zig build --release=small)
for p in zterm zedit zupdater; do (cd "$S/$p" && zig build --release=small); done
(cd "$S/zstore" && zig build --release=safe)
(cd "$S/zmount" && zig build --release=small)
(cd "$S/zweb" && sh build.sh)
(cd "$S/den-task-manager" && zig build --release=small -Dzigos=true)
(cd "$S/zupdate" && zig build-exe src/main.zig -O ReleaseSmall -target x86_64-linux-musl -femit-bin=../out/zigos-update && rm -f ../out/zigos-update.o)
(cd "$S/zigos-sound" && zig build-exe main.zig -O ReleaseSmall -target x86_64-linux-musl -femit-bin=../out/zigos-sound && rm -f ../out/zigos-sound.o)

echo "== install them"
cp "$S/zigbox/zig-out/bin/zigbox" "$R/bin/zigbox"
# applets added in V1.1 (text tools for scripts and .zpatch installers)
for a in grep egrep fgrep head tail cut sort uniq wc tr printf tee ln chmod basename dirname test '['; do
  ln -sfn zigbox "$R/bin/$a"
done
cp "$S/out/zdesk" "$US/bin/zdesk"
# the session: zdesk-session starts zigos-desktop, which runs the chosen desktop through zdesk-inner
install -m 755 "$S/zdesk/session.sh" "$US/bin/zdesk-session"
install -m 755 "$S/zdesk/inner.sh" "$US/bin/zdesk-inner"
install -m 755 "$S/out/zigos-sound" "$US/bin/zigos-sound"
# and wireplumber lets the first program wait for the speakers (it is there before them)
grep -q "Zig OS" "$US/share/wireplumber/scripts/policy-node.lua" || patch -s -d "$US" -p1 < "$REPO/build/universal/wireplumber-wait.patch"
install -m 755 "$S/zdesk/zigos-desktop.sh" "$US/bin/zigos-desktop"
cp "$S/zfiles/zig-out/bin/zfiles" "$US/bin/zfiles"
cp "$S/zsettings/zig-out/bin/zsettings" "$US/bin/zsettings"
cp "$S/zstore/zig-out/bin/zstore" "$US/bin/zstore"
cp "$S/zmount/zig-out/bin/zmount" "$US/bin/zmount"
for p in zterm zedit zupdater; do cp "$S/$p/zig-out/bin/$p" "$US/bin/$p"; done
cp "$S/zweb/out/zweb" "$US/bin/zweb"
# graphics drivers: Mesa with crocus for the older Intel chips. mesa.sh builds the file once
# (10 minutes); ZIGOS_MESA names one that is built already.
MESA=${ZIGOS_MESA:-$DL/zigos-mesa.tar.zst}
[ -s "$MESA" ] || bash "$REPO/build/universal/scripts/mesa.sh" "$MESA"
rm -f "$US"/lib/x86_64-linux-gnu/libgallium-*.so
zstd -dc "$MESA" | tar -C "$US" --strip-components=1 -xf -
cp "$S/out/zigos-update" "$US/bin/zigos-update"
cp "$S/zadmin/zig-out/bin/zadmin" "$US/sbin/zadmin"
# Wolf's own apps, listed under "Your apps" (X-ZigOS-Menu); icons up to 128 px
D=$S/den-task-manager
cp "$D/zig-out/bin/den-task-manager" "$US/bin/den-task-manager"
{ cat "$D/pkg/den-task-manager.desktop"; echo X-ZigOS-Menu=true; } > "$US/share/applications/den-task-manager.desktop"
for s in 16 22 24 32 48 64 128; do
  install -D -m 644 "$D/pkg/icons/$s.png" "$US/share/icons/hicolor/${s}x$s/apps/den-task-manager.png"
done
install -m 4755 "$S/zadmin/zig-out/bin/zoo" "$US/bin/zoo"
# USB sticks: load their drivers at start-up (some PCs never ask for them)
printf 'modprobe usb_storage\nmodprobe uas\necho 2000 > /sys/module/block/parameters/events_dfl_poll_msecs\n' > "$R/etc/rc.d/06-usb-storage.sh"
# drivers left for when they are needed: disc file systems (the kernel loads them on mounting) and
# virtualization (see zdesk-session)
for m in kvm_intel kvm_amd; do
  grep -qx "blacklist $m" "$R/etc/modprobe.d/zigos.conf" || echo "blacklist $m" >> "$R/etc/modprobe.d/zigos.conf"
done
# memory: the Ubuntu kernel holds back far more free memory than a small laptop needs
cp "$REPO/build/universal/rc.d/02-memory.sh" "$REPO/build/universal/rc.d/20-boot-entry.sh" "$R/etc/rc.d/"
# App Store apps: which account each runs as (unlisted = the normal account)
printf '%s\n' "# Which account an App Store app runs as. One line per app:  APP.ID user   or   APP.ID admin" \
  "# Apps not listed run as your normal account (no admin rights). Give an app admin rights" \
  "# only if it really needs them, for example:  org.example.App admin" > "$R/etc/zigos/app-policy"
# window icons for the dock (zdesk finds Icon= through the app's .desktop file)
cat > "$US/share/applications/zsettings.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Settings
Exec=/usr/bin/zsettings
Icon=preferences-system
NoDisplay=true
EOF
cat > "$US/share/applications/zcamera.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Camera
Exec=/usr/bin/zcamera
Icon=accessories-camera
NoDisplay=true
EOF

echo "== Ubuntu packages"
P=$B/pkg; mkdir -p "$P"
(cd "$DL" && for p in yaru-theme-icon librsvg2-2 librsvg2-common shim-signed linux-firmware-amd-graphics \
     linux-firmware-qualcomm-wireless linux-firmware-marvell-wireless linux-firmware-misc libarchive-tools \
     bash coreutils sed mawk findutils diffutils psmisc less nano procps curl libcurl4t64 file libmagic1t64 libmagic-mgc libattr1 \
     grep gzip debianutils; do
   ls ${p}_*.deb >/dev/null 2>&1 || apt-get download -q "$p" 2>&1 | grep -v '^W:' || true
   dpkg-deb -x ${p}_*.deb "$P"
 done)
# icon theme (GTK asks for Yaru) without its cursors, double-size and 256 px copies
rm -rf "$US/share/icons/Yaru"; cp -a "$P/usr/share/icons/Yaru" "$US/share/icons/Yaru"
rm -rf "$US/share/icons/Yaru/cursors" "$US/share/icons/Yaru/cursor.theme" "$US/share/icons/Yaru/"*@2x "$US/share/icons/Yaru/256x256"
gtk-update-icon-cache -q -f -t "$US/share/icons/Yaru"
[ -d "$US/share/icons/hicolor" ] && gtk-update-icon-cache -q -f -t "$US/share/icons/hicolor" || true
# archives: tar / unzip in the terminal, "Extract here" in Files (uses the ISO's libarchive)
cp "$P/usr/bin/bsdtar" "$P/usr/bin/bsdunzip" "$P/usr/bin/bsdcat" "$US/bin/"
ln -sf bsdtar "$US/bin/tar"; ln -sf bsdunzip "$US/bin/unzip"
# standard terminal tools (bash, coreutils, grep, sed, awk, find, diff, curl, nano, ...), all of
# them: install scripts use options zigbox's small versions lack (cp A B DIR, ls -R, ...). In the
# desktop /usr/bin comes before /bin, so they win there; zigbox stays in /bin for the boot
for f in "$P"/usr/bin/* "$P"/usr/sbin/*; do
  n=${f##*/}; d=${f%/*}; d=${d#$P/usr}
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  [ -e "$US$d/$n" ] || cp "$f" "$US$d/$n"
done
for so in libattr.so.1 libcurl.so.4 libmagic.so.1; do
  [ -e "$US/lib/x86_64-linux-gnu/$so" ] || cp -L "$P/usr/lib/x86_64-linux-gnu/$so" "$US/lib/x86_64-linux-gnu/$so"
done
mkdir -p "$US/lib/file" "$US/share/misc"; cp "$P/usr/lib/file/magic.mgc" "$US/lib/file/"; ln -sf ../../lib/file/magic.mgc "$US/share/misc/magic.mgc"
[ -e "$US/bin/which" ] || cp "$P/usr/bin/which.debianutils" "$US/bin/which"
cat > "$R/etc/bash.bashrc" <<'EOF'
# Zig OS: settings for the Terminal (bash)
[ -z "$PS1" ] && return
shopt -s checkwinsize histappend
PS1='\[\e[1;36m\]zigos\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
alias ls='ls --color=auto'
alias grep='grep --color=auto'
EOF
ln -sf mawk "$US/bin/awk"; ln -sf /usr/bin/bash "$B/initrd/bin/bash"
# SVG support for icons (librsvg + its gdk-pixbuf loader)
L=usr/lib/x86_64-linux-gnu
cp -a "$P/$L/librsvg-2.so.2"* "$US/lib/x86_64-linux-gnu/"
LD=lib/x86_64-linux-gnu/gdk-pixbuf-2.0/2.10.0
cp "$P/$L/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so" "$US/$LD/loaders/"
if ! grep -q pixbufloader-svg "$US/$LD/loaders.cache"; then
  LD_LIBRARY_PATH="$P/$L" /usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/gdk-pixbuf-query-loaders \
    "$US/$LD/loaders/libpixbufloader-svg.so" | sed -n '/^"/,$p' | sed "s|$US/|/usr/|" >> "$US/$LD/loaders.cache"
  grep -q '"/usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so"' "$US/$LD/loaders.cache"
fi
rm -f "$US/lib/zigos/fbx64.efi" # V1.1-V1.3; zadmin now puts GRUB under that name in EFI/BOOT
cmp "$P/usr/lib/shim/shimx64.efi.dualsigned" "$US/lib/zigos/shimx64.efi"

echo "== Den Penthouse, Den Text Editor, Den Penthouse Room"
bash "$REPO/build/universal/scripts/den-apps.sh" "$US" "$R/etc" "$B/den" > "$B/den-apps.log" 2>&1 || { tail -20 "$B/den-apps.log"; exit 1; }

echo "== firmware"
F=$P/lib/firmware; FW=$US/lib/firmware
add_fw() { # copy, store uncompressed (squashfs packs it better)
  local rel=$1
  mkdir -p "$FW/$(dirname "$rel")"
  if [ -L "$F/$rel" ]; then t=$(readlink "$F/$rel"); ln -sfn "${t%.zst}" "$FW/${rel%.zst}"
  else case $rel in *.zst) zstd -dqf "$F/$rel" -o "$FW/${rel%.zst}";; *) cp "$F/$rel" "$FW/$rel";; esac; fi
}
# AMD: laptop/desktop GPUs from 2014 on (older ones use radeon); not server, RDNA4, Radeon VII,
# Vega 56/64, RX 6800/6900 desktop cards or Kaby Lake-G (keeps the ISO under the 500 MiB file limit)
(cd "$F" && find amdgpu mrvl ath9k_htc htc_7010.fw.zst htc_9271.fw.zst carl9170-1.fw.zst \( -type f -o -type l \) \
   | grep -vE '^amdgpu/(aldebaran|arcturus|gc_9_4_3|psp_13_0_6|psp_13_0_14|sdma_4_4_2|vcn_4_0_3|cyan_skillfish|gc_12|psp_14|smu_14|sdma_7|vcn_5|dcn_4_0|vega20|vega10|vega12|vegam|sienna_cichlid|navi12|tahiti|pitcairn|verde|oland|hainan|bonaire|hawaii|kaveri|kabini|mullins)' \
   | grep -vE '^mrvl/(cpt|prestera)') | while read -r f; do add_fw "$f"; done

echo "== boot-critical disk drivers in the initramfs"
MU=$US/lib/modules/$V; MR=$R/usr/lib/modules/$V
want="vmd ufshcd-core ufshcd-pci megaraid_sas hv_storvsc vmw_pvscsi"
add_mod() {
  local m=$1 path
  path=$(grep -E "(^|/)${m//-/[-_]}\.ko(\.zst)?:" "$MU/modules.dep" | head -1 | cut -d: -f1) || true
  [ -n "$path" ] || { echo "  no module $m"; return 0; }
  [ -e "$MR/${path%.zst}" ] || [ -e "$MR/${path%.zst}.zst" ] || [ -e "$MR/$path" ] && return 0
  mkdir -p "$MR/$(dirname "$path")"; cp "$MU/$path" "$MR/$path"
  for d in $(grep -E "^$path:" "$MU/modules.dep" | cut -d: -f2); do add_mod "$(basename "${d%.zst}" .ko)"; done
}
for m in $want; do add_mod "$m"; done
depmod -b "$R/usr" "$V"

# kernel developers' modules: the kernel's own test programs and its header files. No hardware uses
# them, and they are over 9 MB (the room the Den apps need under the 500 MiB file limit)
for m in kernel/kheaders lib/test_bpf; do
  rm -f "$MU/kernel/$m.ko"; sed -i "\|^kernel/$m\.ko|d" "$MU/modules.dep"
done

# library list (/etc/ld.so.cache): install scripts look libraries up with `ldconfig -p`
ln -sf /usr/sbin/ldconfig "$R/sbin/ldconfig"; ln -sf /usr/sbin/ldconfig.real "$R/sbin/ldconfig.real"
T=$B/ldroot; rm -rf "$T"; mkdir -p "$T"
cp -al "$US" "$T/usr"; cp -a "$R/etc" "$T/etc"; ln -s usr/lib "$T/lib"; ln -s usr/lib64 "$T/lib64"
/sbin/ldconfig -r "$T" 2>/dev/null; cp "$T/etc/ld.so.cache" "$R/etc/"; rm -rf "$T"

echo "== version files"
BUILD_ID="$(date -u +%Y%m%d%H%M%S)-$(head -c6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
echo "Zig OS $VERSION ($(date -u +%F))" > "$R/etc/zigos/version"
echo universal > "$R/etc/zigos/edition"
echo "$TAG" > "$R/etc/zigos/release-tag"
date -u +%F > "$R/etc/zigos/build-date"
echo "https://api.github.com/repos/Wolf-G88/Zig-OS/releases/latest" > "$R/etc/zigos/update-url"
echo "$BUILD_ID" > "$R/etc/zigos/build-id"
echo "$BUILD_ID" > "$B/iso/zigos/build-id"

# debug info stays in the build folders (saves over 1 MB in the ISO)
strip "$US/bin/zdesk" "$US/bin/zigos-drivers"

echo "== pack"
# BIOS start: VESA mode for the generic framebuffer when no graphics driver fits (UEFI has GOP)
grep -q "vga=791" "$B/iso/boot/isolinux/isolinux.cfg" || sed -i "s|^  APPEND |  APPEND vga=791 |" "$B/iso/boot/isolinux/isolinux.cfg"
rm -f "$B/iso/zigos/usr.sqfs"
mksquashfs "$US" "$B/iso/zigos/usr.sqfs" -comp zstd -Xcompression-level 22 -b 1M -no-progress -quiet -all-root
(cd "$R" && find . | LC_ALL=C sort | cpio -o -H newc --quiet -R 0:0) | zstd -q -19 -T0 -f -o "$B/iso/boot/initrd.zst"
rm -f "$B/efiboot.img"
mkfs.vfat -C -n ZIGOS "$B/efiboot.img" 8192 >/dev/null
mmd -i "$B/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "$B/efiboot.img" "$B/iso/EFI/BOOT/BOOTX64.EFI" "$B/iso/EFI/BOOT/grubx64.efi" "$B/iso/EFI/BOOT/mmx64.efi" ::/EFI/BOOT/
cp /usr/lib/ISOLINUX/isolinux.bin /usr/lib/syslinux/modules/bios/ldlinux.c32 "$B/iso/boot/isolinux/"
rm -f "$B/iso/boot/isolinux/boot.cat" "$OUT"
xorriso -as mkisofs -iso-level 3 -full-iso9660-filenames -volid ZIGOS \
  -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \
  -b boot/isolinux/isolinux.bin -c boot/isolinux/boot.cat -no-emul-boot -boot-load-size 4 -boot-info-table \
  -eltorito-alt-boot -e --interval:appended_partition_2:all:: -no-emul-boot -isohybrid-gpt-basdat \
  -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$B/efiboot.img" \
  -output "$OUT" "$B/iso" 2>&1 | grep -iE 'error|fail' || true
size=$(stat -c %s "$OUT")
echo "$OUT: $((size >> 20)) MB, build $BUILD_ID, tag $TAG"
[ "$size" -lt $((695 << 20)) ] || { echo "ISO is too big for a CD-R"; exit 1; }
(cd "$(dirname "$OUT")" && sha256sum "$(basename "$OUT")" > "$(basename "$OUT").sha256")
