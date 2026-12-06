#!/bin/bash
# Build zfiles + zmount and stage the "files" overlay for the Zig OS ISO.
#   ./build-overlay.sh OUTDIR     -> OUTDIR/overlay.tar.zst, deps.txt, kernel-files.config, NOTES.md
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/out}
ST=$HERE/stage
rm -rf "$ST"; mkdir -p "$ST" "$OUT"
(cd "$HERE/zmount" && zig build --release=small)
(cd "$HERE/app" && zig build --release=small)

inst() { install -D -m "$1" "$2" "$ST$3"; }
inst 755 "$HERE/app/zig-out/bin/zfiles" /usr/bin/zfiles
ln -s zfiles "$ST/usr/bin/zoo-ask"
inst 755 "$HERE/zmount/zig-out/bin/zmount" /usr/bin/zmount

# App icons (absolute PNG paths, 128 px)
mkdir -p "$ST/usr/share/icons/zigos"
env -u WAYLAND_DISPLAY -u DISPLAY "$HERE/app/zig-out/bin/zfiles" --render-icon "$ST/usr/share/icons/zigos/zfiles.png"
rsvg-convert -w 128 -h 128 /usr/share/icons/hicolor/scalable/apps/gparted.svg -o "$ST/usr/share/icons/zigos/gparted.png"

mkdir -p "$ST/usr/share/applications"
cat > "$ST/usr/share/applications/zfiles.desktop" <<'D'
[Desktop Entry]
Type=Application
Name=Files
Comment=Pictures, documents, USB sticks and SD cards
Exec=/usr/bin/zfiles %U
Icon=/usr/share/icons/zigos/zfiles.png
Categories=Utility;FileManager;
MimeType=inode/directory;
X-ZigOS-Dock=true
D
cat > "$ST/usr/share/applications/gparted.desktop" <<'D'
[Desktop Entry]
Type=Application
Name=Disks (GParted)
Comment=Format and partition drives, USB sticks and SD cards
Exec=zoo /usr/bin/zmount gparted
Icon=/usr/share/icons/zigos/gparted.png
Categories=System;
D
# Folders open in Files (GIO reads this).
mkdir -p "$ST/etc/xdg"
printf '[Default Applications]\ninode/directory=zfiles.desktop\n' > "$ST/etc/xdg/mimeapps.list"
mkdir -p "$ST/media"

# GParted and the filesystem tools it drives. mke2fs/mkfs.ext4/mkfs.fat/mkfs.vfat
# come from the installer overlay (static), so they are not shipped here.
inst 755 /usr/libexec/gpartedbin /usr/libexec/gpartedbin
for b in e2fsck resize2fs tune2fs dumpe2fs e2image fsck.fat fatlabel mkfs.exfat fsck.exfat tune.exfat exfatlabel \
         mkntfs ntfsresize ntfslabel ntfsclone blkid parted partprobe; do
  inst 755 "$(readlink -f /usr/sbin/$b)" /usr/sbin/$b
done
for b in ntfsfix ntfsinfo; do inst 755 /usr/bin/$b /usr/bin/$b; done
ln -sf e2fsck "$ST/usr/sbin/fsck.ext4"; ln -sf e2fsck "$ST/usr/sbin/fsck.ext2"; ln -sf e2fsck "$ST/usr/sbin/fsck.ext3"
ln -sf tune2fs "$ST/usr/sbin/e2label"; ln -sf fsck.fat "$ST/usr/sbin/fsck.vfat"; ln -sf fatlabel "$ST/usr/sbin/dosfslabel"
mkdir -p "$ST/usr/share/gparted"

# Picture formats beyond the built-in JPEG/PNG/GIF/BMP/TIFF: WebP and iPhone HEIC.
L=/usr/lib/x86_64-linux-gnu
for f in $L/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-webp.so $L/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-heif.so \
         $L/libheif/plugins/libheif-libde265.so $L/libheif/plugins/libheif-dav1d.so; do
  [ -e "$f" ] && inst 644 "$f" "${f}"
done

# deps.txt: Ubuntu packages providing every shared library our binaries load.
find "$ST" -type f -perm -u+x -o -name '*.so' -type f | while read -r f; do
  file -b "$f" | grep -q 'dynamically linked' || continue
  ldd "$f" 2>/dev/null | awk '/=> \//{print $3}'
done | sort -u | while read -r lib; do
  alt=$lib; case "$lib" in /lib/*|/lib64/*) alt=/usr$lib ;; /usr/lib/*) alt=${lib#/usr} ;; esac
  for q in "$lib" "$alt" "$(readlink -f "$lib")"; do dpkg -S "$q" 2>/dev/null || true; done | grep -v '^diversion' | sed -n 1p | grep . || echo "MISSING $lib" >&2
done | cut -d: -f1 | sort -u > "$OUT/deps.txt"
# Runtime data the GTK apps need (not shared libs, so name them explicitly).
printf '%s\n' shared-mime-info libheif1 libde265-0 libdav1d7 libwebp7 libwebpdemux2 libwebpmux3 >> "$OUT/deps.txt"
sort -u -o "$OUT/deps.txt" "$OUT/deps.txt"

chown -R 0:0 "$ST"
tar --zstd -C "$ST" -cf "$OUT/overlay.tar.zst" .
cp "$HERE/kernel-files.config" "$OUT/kernel-files.config"
(cd "$ST" && find . ! -type d | sort) > "$OUT/manifest.txt"
du -sh "$ST" "$OUT/overlay.tar.zst"
