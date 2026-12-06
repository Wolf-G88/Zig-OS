#!/bin/bash
# Builds the ZWeb overlay: binary, desktop entry, icon, WebKit helpers, TLS module,
# a lean GStreamer plugin set, spell-check provider. Shared libs go in deps.txt.
set -e
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$HERE/stage; OUT=${1:-$HERE/out}
L=/usr/lib/x86_64-linux-gnu; G=$L/gstreamer-1.0
rm -rf "$ROOT" && mkdir -p "$ROOT" "$OUT"
cp_p(){ for f in "$@"; do mkdir -p "$ROOT$(dirname "$f")"; cp -a "$f" "$ROOT$f"; done; }
install -Dm755 "$HERE/../out/zweb" "$ROOT/usr/bin/zweb"
install -Dm644 "$HERE/zweb.desktop" "$ROOT/usr/share/applications/zweb.desktop"
install -Dm644 "$HERE/zweb.png" "$ROOT/usr/share/icons/zigos/zweb.png"
install -Dm644 "$HERE/zweb.png" "$ROOT/usr/share/icons/hicolor/128x128/apps/zweb.png"
# WebKit helper processes + injected bundle (not plain shared libs)
cp_p $L/webkit2gtk-4.1
rm -f "$ROOT$L/webkit2gtk-4.1/MiniBrowser"
# HTTPS for libsoup/GIO
cp_p $L/gio/modules/libgiognutls.so
cp_p /etc/ssl/certs/ca-certificates.crt
# GStreamer: playback + WebM (VP8/VP9/Opus/Vorbis) + MP4 demux + HW decode (VA) + H.264 (openh264) + pulse/pipewire out
for p in app audioconvert audioresample audiorate playback typefindfunctions videoconvertscale videorate volume \
         opus opusparse vorbis ogg gio rawparse opengl isomp4 matroska vpx audioparsers autodetect id3demux \
         wavparse pulseaudio va videoparsersbad openh264 coreelements; do
  f=$G/libgst$p.so; [ -e "$f" ] && cp_p "$f" || echo "missing plugin $p" >&2
done
cp_p $L/gstreamer1.0/gstreamer-1.0/gst-plugin-scanner
# spell check (en_US hunspell)
cp_p $L/enchant-2/enchant_hunspell.so
[ -d /usr/share/hunspell ] && cp_p /usr/share/hunspell/en_US.aff /usr/share/hunspell/en_US.dic
# deps.txt: Ubuntu packages owning every shared lib the ELF files need
EXCL='^(libc6|libgbm1|libegl-mesa0|mesa-libgallium|libgl1-mesa-dri|libllvm.*)$'
find "$ROOT" -type f \( -perm -u+x -o -name '*.so*' \) -exec sh -c 'file -b "$1" | grep -q ELF && ldd "$1"' _ {} \; 2>/dev/null \
 | awk '/=>/ && $3 ~ /^\// {print $3}' | sort -u | while read -r lib; do
   case "$lib" in "$ROOT"*) continue;; esac
   r=$(readlink -f "$lib"); dpkg -S "$r" 2>/dev/null || dpkg -S "${r#/usr}" 2>/dev/null || dpkg -S "$lib" 2>/dev/null || echo "UNOWNED: $lib" >&2
 done | cut -d: -f1 | sort -u | grep -v ' ' | grep -Ev "$EXCL" > "$OUT/deps.txt"
printf '%s\n' hunspell-en-us glib-networking-common gsettings-desktop-schemas >> "$OUT/deps.txt"
chown -R 0:0 "$ROOT" 2>/dev/null || true
tar --zstd --owner=0 --group=0 -C "$ROOT" -cf "$OUT/overlay.tar.zst" .
du -sh "$ROOT"; ls -l "$OUT"
