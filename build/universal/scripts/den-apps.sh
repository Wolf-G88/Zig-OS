#!/bin/bash
# Wolf's Den apps for the image: Den Penthouse (files), Den Text Editor and Den Penthouse Room
# (a second desktop). Built from their own public repositories at the commits below (MIT, see
# THIRD-PARTY.md); nothing of them is kept or changed here. Den Task Manager is in src/.
#
#   den-apps.sh USR ETC WORKDIR     USR and ETC: the image's /usr and /etc
#
# Needs zig 0.15.2 on PATH, git 2.42 or newer, dpkg-deb, and what Room's README lists (meson,
# ninja, wayland, drm, libinput, xcb headers); see docs/BUILDING.md.
set -euo pipefail
US=$(realpath "$1"); ETC=$(realpath "$2"); W=$(realpath -m "$3")
PENTHOUSE=8718ecde76c21de1da58337204c68e7a9b091dfb1ba978b5dabde0f0f8873d0a # 0.2.9, editor 0.1.2
ROOM=15e3cb1ea9aa55e013fae5b5e23e44cc260ce59432885fec4a1d47af2a750a79      # 0.1.23

get() { # REPOSITORY COMMIT: the source, checked by its commit number
  [ "$(git -C "$W/$1" rev-parse HEAD 2>/dev/null)" = "$2" ] && return
  rm -rf "${W:?}/$1"; mkdir -p "$W/$1"
  git -C "$W/$1" init -q --object-format=sha256
  git -C "$W/$1" fetch -q --depth 1 "https://github.com/Wolf-G88/$1" "$2"
  git -C "$W/$1" checkout -q FETCH_HEAD
}
get Den-Penthouse $PENTHOUSE
get Den-Penthouse-Room $ROOM
(cd "$W/Den-Penthouse" && ZIG=zig pkg/make.sh && ZIG=zig pkg/editor/make.sh) >/dev/null
(cd "$W/Den-Penthouse-Room" && zig build --release=safe -Dstrip) >/dev/null

# Their files, put into /usr (updates replace /usr, not /usr/local). The packages' install
# scripts don't run, so nothing takes over by itself. Left out: what only software centers and
# other login screens read, and icons over 128 px.
X=$W/x; rm -rf "$X"; mkdir "$X"
for d in "$W"/Den-Penthouse/dist/*_amd64.deb; do dpkg-deb -x "$d" "$X"; done
"$W/Den-Penthouse-Room/pkg/zigos/install.sh" "$X" >/dev/null # with its settings and Wi-Fi command for Zig OS
for d in "$X"/usr/share/icons/hicolor/*/; do
  s=$(basename "$d"); [ "${s%x*}" -le 128 ] || rm -rf "$d"
done
rm -rf "$X"/usr/share/{swcatalog,metainfo,wayland-sessions}
find "$X/usr/share/doc" -type f ! -name copyright ! -name shortcuts.conf -delete
for a in penthouse den-text-editor; do # listed under "Your apps"
  sed -i 's/^Type=Application$/&\nX-ZigOS-Menu=true/' "$X/usr/share/applications/$a.desktop"
done
# in Room, folders open in Den Penthouse (its settings for Zig OS name the original Files), and
# icons come from the theme Zig OS has
sed -i -e "s/^apps.files = zfiles\$/apps.files = penthouse/" -e "\$ a icons = Yaru" "$X/usr/share/den-room/defaults.conf"
grep -q '^apps.files = penthouse$' "$X/usr/share/den-room/defaults.conf"
cp -a "$X/usr/." "$US/"
cp -a "$X/etc/." "$ETC/"

# What they need besides: pactl (sound levels), the wlroots portal (screen sharing), setsid (Room
# starts every program with it), pkill, and xdg-utils (opening files and links)
mkdir -p "$W/deb"; P=$W/pkg; rm -rf "$P"
(cd "$W/deb" && for p in pulseaudio-utils xdg-desktop-portal-wlr libinih1 util-linux xdg-utils; do
   ls ${p}_*.deb >/dev/null 2>&1 || apt-get download -q "$p" 2>&1 | grep -v '^W:' || true
   dpkg-deb -x ${p}_*.deb "$P"
 done)
cp "$P/usr/bin/"{pactl,setsid,xdg-open,xdg-mime,xdg-settings} "$US/bin/"
ln -sf pgrep "$US/bin/pkill"
mkdir -p "$US/libexec"; cp "$P/usr/libexec/xdg-desktop-portal-wlr" "$US/libexec/"
cp -a "$P"/usr/lib/x86_64-linux-gnu/libinih.so.* "$US/lib/x86_64-linux-gnu/"
cp "$P/usr/share/xdg-desktop-portal/portals/wlr.portal" "$US/share/xdg-desktop-portal/portals/"
grep -v ^SystemdService "$P/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.wlr.service" \
  > "$US/share/dbus-1/services/org.freedesktop.impl.portal.desktop.wlr.service"
glib-compile-schemas "$US/share/glib-2.0/schemas"
# Room's menu lists every program; the terminal is zterm, the others are leftovers of early builds
for f in "$US"/share/applications/org.codeberg.dnkl.foot*.desktop; do
  grep -q '^NoDisplay' "$f" || sed -i 's/^Type=Application$/&\nNoDisplay=true/' "$f"
done
# and Zig OS's own programs belong in it: Settings is also the way back to the original desktop.
# (The original desktop has them in its own menu and does not read these.)
for a in zterm zedit zcamera zsettings; do sed -i '/^NoDisplay=true$/d' "$US/share/applications/$a.desktop"; done
sed -i 's/^Name=Settings$/Name=Zig OS Settings/' "$US/share/applications/zsettings.desktop"
[ ! -e "$US/share/icons/hicolor/icon-theme.cache" ] || gtk-update-icon-cache -q -f -t "$US/share/icons/hicolor"

# "Zig OS" instead of "Linux" where programs show the system's name
printf 'NAME="Zig OS"\nPRETTY_NAME="Zig OS"\nID=zigos\nHOME_URL="https://github.com/Wolf-G88/Zig-OS"\n' > "$ETC/os-release"
