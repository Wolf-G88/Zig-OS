#!/bin/sh
# Assemble the full Zig OS root tree in out/rootfs:
#   Ubuntu runtime libs (desk/root) + zigbox + zdesk + firmware + config,
#   then overlays from /mnt/project-files/zig-os/*/overlay.tar.zst.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
R=$ROOT/out/rootfs
rm -rf "$R"; mkdir -p "$R"
cp -a "${DESKROOT:-$ROOT/desk2/root}/." "$R/"

# usr-merge: Ubuntu's /lib and /bin content goes to /usr; /bin stays ours (zigbox).
mkdir -p "$R/usr/lib" "$R/usr/bin"
if [ -d "$R/lib" ] && [ ! -L "$R/lib" ]; then cp -a "$R/lib/." "$R/usr/lib/"; rm -rf "$R/lib"; fi
if [ -d "$R/bin" ] && [ ! -L "$R/bin" ]; then cp -a "$R/bin/." "$R/usr/bin/"; rm -rf "$R/bin"; fi
ln -sfn usr/lib "$R/lib"; ln -sfn usr/lib64 "$R/lib64"

# trim: fonts other than DejaVu + Liberation, TeX, docs, locales, most icons/gconv/terminfo
find "$R/usr/share/fonts" -mindepth 1 -maxdepth 2 ! -path "*dejavu*" ! -path "*liberation*" ! -name truetype -exec rm -rf {} + 2>/dev/null || true
rm -rf "$R/usr/share/texmf" "$R/usr/share/doc" "$R/usr/share/man" "$R/usr/share/info" "$R/usr/share/locale" \
  "$R/usr/share/lintian" "$R/usr/share/bug" "$R/usr/share/icons/Humanity" "$R/usr/share/icons/Humanity-Dark" \
  "$R/usr/share/gtk-doc" "$R/usr/share/help" "$R/usr/include" "$R/var/cache" "$R/var/lib/dpkg" "$R/usr/share/X11/locale"
find "$R" -name "*.a" -delete
find "$R/usr/lib/x86_64-linux-gnu/gconv" -type f ! -name "gconv-modules*" ! -name "UTF-*" ! -name "UNICODE*" ! -name "ISO8859-1.so" ! -name "ISO8859-15.so" ! -name "CP1252.so" -delete 2>/dev/null || true
rm -rf "$R/usr/lib/x86_64-linux-gnu/gconv/gconv-modules.d"
find "$R/usr/share/terminfo" -type f ! -name "linux" ! -name "xterm*" ! -name "foot*" ! -name "vt100" ! -name "dumb" -delete 2>/dev/null || true

# Zig parts
mkdir -p "$R/bin" "$R/sbin" "$R/etc/rc.d" "$R/proc" "$R/sys" "$R/dev" "$R/run" "$R/tmp" "$R/root" "$R/mnt" "$R/var/log" "$R/usr/share/zigos" "$R/usr/lib/firmware"
chmod 1777 "$R/tmp"; chmod 700 "$R/root"
cp "$ROOT/zigbox/zig-out/bin/zigbox" "$R/bin/zigbox"
for a in $("$R/bin/zigbox" | awk 'NR>1 {print $1}'); do ln -sfn zigbox "$R/bin/$a"; done
ln -sfn zigbox "$R/bin/sh"; ln -sfn /bin/zigbox "$R/init"; ln -sfn /bin/zigbox "$R/sbin/init"
cp "$ROOT/rootfs/wpa_supplicant" "$R/bin/wpa_supplicant"
cp -a "$ROOT/rootfs/firmware/." "$R/usr/lib/firmware/"
cp "$ROOT/rootfs/etc-rc" "$R/etc/rc"
cp "$ROOT/out/zdesk" "$R/usr/bin/zdesk"
cp "$ROOT/zdesk/assets/wallpaper.bgra" "$R/usr/share/zigos/"
# Wolf's desktop icon art, if present: art/icons/{computer,trash-empty,trash-full}.png -> 64x64 BGRA
mkdir -p "$R/usr/share/zigos/icons"
for png in /mnt/project-files/zig-os/art/icons/*.png; do
  [ -f "$png" ] || continue
  python3 -I -c 'import sys; from PIL import Image; im=Image.open(sys.argv[1]).convert("RGBA").resize((64,64), Image.LANCZOS); r,g,b,a=im.split(); open(sys.argv[2],"wb").write(Image.merge("RGBA",(b,g,r,a)).tobytes())' "$png" "$R/usr/share/zigos/icons/$(basename "$png" .png).bgra"
done
cp "$ROOT/zdesk/session.sh" "$R/usr/bin/zdesk-session"
cp "$ROOT/zdesk/inner.sh" "$R/usr/bin/zdesk-inner"
cp "$ROOT/zdesk/50-desktop.sh" "$R/etc/rc.d/50-desktop.sh"

# basic /etc
echo zigos > "$R/etc/hostname"
printf 'root:x:0:0:root:/root:/bin/sh\nmessagebus:x:100:101::/run/dbus:/bin/false\n' > "$R/etc/passwd"
printf 'root:x:0:\nvideo:x:44:\naudio:x:29:\ninput:x:105:\nmessagebus:x:101:\n' > "$R/etc/group"
printf '127.0.0.1 localhost zigos\n::1 localhost\n' > "$R/etc/hosts"
printf 'passwd: files\ngroup: files\nhosts: files dns\n' > "$R/etc/nsswitch.conf"
echo 5a1f0c0de0f5a1f0c0de0f5a1f0c0de0 > "$R/etc/machine-id"
cp /usr/share/zoneinfo/America/Chicago "$R/etc/localtime"

# overlays from the other threads
for o in /mnt/project-files/zig-os/*/overlay.tar.zst; do
  [ -f "$o" ] || continue
  echo "overlay: $o"
  tar --zstd -xpf "$o" -C "$R" --no-same-owner 2>/dev/null
  # recreate absolute symlinks the extractor saved as plain files
  tar --zstd -tvf "$o" | awk '$1 ~ /^l/ {n=index($0," -> "); s=substr($0,1,n-1); sub(/.* \.?\/?/,"",s); print s "\t" substr($0,n+4)}' |
  while IFS="$(printf '\t')" read -r p tgt; do
    if [ -f "$R/$p" ] && [ ! -L "$R/$p" ]; then rm -f "$R/$p"; ln -s "$tgt" "$R/$p"; fi
  done
done

# fonts: make the generic families resolve to DejaVu (+ Liberation for web metrics)
cat > "$R/etc/fonts/local.conf" <<'FC'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <alias><family>monospace</family><prefer><family>DejaVu Sans Mono</family><family>Liberation Mono</family></prefer></alias>
  <alias><family>sans-serif</family><prefer><family>DejaVu Sans</family><family>Liberation Sans</family></prefer></alias>
  <alias><family>serif</family><prefer><family>DejaVu Serif</family><family>Liberation Serif</family></prefer></alias>
</fontconfig>
FC
mkdir -p "$R/etc/xdg/foot"
printf '[main]\nfont=DejaVu Sans Mono:size=11\ntitle=Terminal\nlocked-title=yes\n' > "$R/etc/xdg/foot/foot.ini"
# keep kernel interface names (wlan0): udev's default policy would rename Wi-Fi to wlp1s0
mkdir -p "$R/etc/systemd/network"
printf '[Match]\nOriginalName=*\n\n[Link]\nNamePolicy=kernel\nMACAddressPolicy=none\n' > "$R/etc/systemd/network/99-default.link"
# test-only additions (e.g. hostapd for the fake Wi-Fi test)
[ -n "$TEST_OVERLAY" ] && cp -a "$TEST_OVERLAY/." "$R/"

# package triggers that dpkg would have run: mime, gsettings schemas, pixbuf loaders, font cache
update-mime-database "$R/usr/share/mime"
glib-compile-schemas "$R/usr/share/glib-2.0/schemas"
PB=$R/usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0
GDK_PIXBUF_MODULEDIR=$PB/2.10.0/loaders $PB/gdk-pixbuf-query-loaders | sed "s|$R||g" > $PB/2.10.0/loaders.cache
fc-cache -s -y "$R" >/dev/null 2>&1 || true
# not needed at runtime: debconf/newt bits and the libxml2 -> ICU (32 MB) chain they pulled in
rm -rf "$R/usr/lib/cdebconf" "$R/usr/bin/update-mime-database"
rm -f "$R"/usr/lib/x86_64-linux-gnu/libnewt.so* "$R"/usr/lib/x86_64-linux-gnu/libslang.so*

# WebKit (ZWeb) libs, ~125 MB, also go on a squashfs; symlinks keep the usual paths.
L=$R/usr/lib/x86_64-linux-gnu
if ls "$L"/libwebkit2gtk-4.1.so.0.* >/dev/null 2>&1; then
  S=$ROOT/out/webkit-stage; rm -rf "$S"; mkdir -p "$S"
  for f in $(cd "$L" && ls -d libwebkit2gtk-4.1.so.0.* libjavascriptcoregtk-4.1.so.0.* webkit2gtk-4.1); do
    mv "$L/$f" "$S/$f"; ln -s "/opt/webkit/$f" "$L/$f"
  done
  rm -f "$R/opt/webkit.sqfs"
  mksquashfs "$S" "$R/opt/webkit.sqfs" -comp zstd -Xcompression-level 19 -b 1M -no-progress -quiet -all-root
  rm -rf "$S"; mkdir -p "$R/opt/webkit"
fi

# installed-system kernel for the installer (built by desktop-iso.sh before this script)
[ -f "$ROOT/out/zigos-disk.efi" ] && cp "$ROOT/out/zigos-disk.efi" "$R/usr/lib/zigos/zigos-disk.efi"
mkdir -p "$R/media"
ls -l "$R/usr/bin/zoo" 2>/dev/null || true

# Firefox lives on a zstd squashfs (100 MB instead of 304 MB in RAM); 20-firefox.sh mounts it.
if [ -d "$R/opt/firefox" ] && [ ! -L "$R/opt/firefox" ]; then
  rm -f "$R/opt/firefox.sqfs"
  mksquashfs "$R/opt/firefox" "$R/opt/firefox.sqfs" -comp zstd -Xcompression-level 19 -b 1M -no-progress -quiet -all-root
  rm -rf "$R/opt/firefox"; mkdir -p "$R/opt/firefox"
fi
# zigos-media mounts /usr (live), Firefox and WebKit squashfs before anything else runs
printf 'zigos-media\n' > "$R/etc/rc.d/01-media.sh"
# warm the page cache with Firefox's big files once the desktop is up, so the first
# click opens it quickly even from a slow USB stick
printf 'sh -c "sleep 15; cat /opt/firefox/libxul.so /opt/firefox/omni.ja /opt/firefox/browser/omni.ja > /dev/null" &\n' > "$R/etc/rc.d/60-prewarm.sh"
# version shown by the updater ("Updating from X to Y")
mkdir -p "$R/etc/zigos"
echo "Zig OS ${ZIGOS_VERSION:-build $(date -u +%F)} ($(date -u +%F))" > "$R/etc/zigos/version"
du -sh "$R"
