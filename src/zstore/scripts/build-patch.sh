#!/bin/bash
# Stage the App Store patch: files/ tree + install.sh, then squash it into a .zpatch.
#   build-patch.sh OUT.zpatch
set -euo pipefail
OUT=$1
ST=/root/patch-stage
rm -rf $ST; mkdir -p $ST/files
F=$ST/files
inst() { install -D -m "$1" "$2" "$F$3"; }
# store + desktop
inst 755 /root/zstore/zig-out/bin/zstore /usr/bin/zstore
inst 755 /root/zd/out/zdesk /usr/bin/zdesk.new
inst 644 /root/art/band.jpg /usr/share/zigos/store/band.jpg
inst 644 /root/art/store-44.bgra /usr/share/zigos/icons/store-44.bgra
inst 644 /root/art/store-64.bgra /usr/share/zigos/icons/store-64.bgra
inst 644 /root/art/store-128.png /usr/share/icons/zigos/zstore.png
mkdir -p $F/usr/share/applications
cat > $F/usr/share/applications/zstore.desktop <<'D'
[Desktop Entry]
Type=Application
Name=App Store
Comment=Find, install, update and remove apps from Flathub
Exec=/usr/bin/zstore
Icon=/usr/share/icons/zigos/zstore.png
Categories=System;PackageManager;
X-ZigOS-Dock=true
D
# Flatpak and what it needs
for b in /usr/bin/flatpak /usr/bin/bwrap /usr/bin/xdg-dbus-proxy /usr/bin/gpg /usr/bin/gpgconf /usr/bin/Xwayland /usr/bin/xkbcomp; do inst 755 $b $b; done
for b in flatpak-session-helper flatpak-portal flatpak-validate-icon; do inst 755 /usr/libexec/$b /usr/libexec/$b; done
for s in org.freedesktop.Flatpak.service org.freedesktop.portal.Flatpak.service; do inst 644 /usr/share/dbus-1/services/$s /usr/share/dbus-1/services/$s; done
for l in $(cat /root/work/missing.txt); do inst 644 $(readlink -f $l) /usr/lib/x86_64-linux-gnu/$(basename $l); done
mkdir -p $F/etc/flatpak/remotes.d
# Desktop portal: links in apps open in Firefox (sign-ins), normal file dialogs
for b in xdg-desktop-portal xdg-desktop-portal-gtk xdg-permission-store; do inst 755 /usr/libexec/$b /usr/libexec/$b; done
for s in org.freedesktop.portal.Desktop.service org.freedesktop.impl.portal.desktop.gtk.service org.freedesktop.impl.portal.PermissionStore.service; do
  sed '/^SystemdService=/d; /^AssumedAppArmorLabel=/d' /usr/share/dbus-1/services/$s > /tmp/$s; inst 644 /tmp/$s /usr/share/dbus-1/services/$s; done
inst 644 /usr/share/xdg-desktop-portal/portals/gtk.portal /usr/share/xdg-desktop-portal/portals/gtk.portal
mkdir -p $F/usr/share/xdg-desktop-portal
printf '[preferred]\ndefault=gtk\n' > $F/usr/share/xdg-desktop-portal/zigos-portals.conf
mkdir -p $F/etc/xdg
printf '[Default Applications]\ninode/directory=zfiles.desktop\nx-scheme-handler/http=firefox.desktop\nx-scheme-handler/https=firefox.desktop\ntext/html=firefox.desktop\napplication/pdf=firefox.desktop\n' > $F/etc/xdg/mimeapps.list
# Bluetooth + touchpad update (included so this patch is complete on its own)
for f in $(cd /tmp/zp/tp/files && find . -type f ! -name zdesk.new); do
  install -D -m $(stat -c %a /tmp/zp/tp/files/$f) /tmp/zp/tp/files/$f $F/${f#./}
done
# install.sh: one plain line per file (zigbox sh: no loops, no globs)
{
  echo "echo Installing the Zig OS App Store update..."
  (cd $F && find . -type d | sort | sed 's#^\.#mkdir -p #')
  echo "mkdir -p /var/lib/flatpak"
  echo "mkdir -p /var/tmp"
  # programs that may be running (bluetoothd, flatpak helpers): copy beside, then rename over
  (cd $F && find . -type f ! -name zdesk.new | sort | grep -E '/(bin|sbin|libexec)/' | sed 's#^\./\(.*\)#cp /mnt/files/\1 /\1.new\nmv /\1.new /\1#')
  (cd $F && find . -type f ! -name zdesk.new | sort | grep -vE '/(bin|sbin|libexec)/' | sed 's#^\./\(.*\)#cp /mnt/files/\1 /\1#')
  echo "cp /mnt/files/usr/bin/zdesk.new /usr/bin/zdesk.new"
  echo "mv /usr/bin/zdesk.new /usr/bin/zdesk"
  echo "echo Zig OS milestone 8 + Bluetooth + tap-to-click + App Store \(2026-12-05\) > /etc/zigos/version"
  echo "sync"
  echo "echo"
  echo "echo Done. Restart the laptop \(menu, Restart\). Then click the App Store icon in the dock."
} > $ST/install.sh
sed -i 's#^mkdir -p $##; /^mkdir -p \/\?$/d' $ST/install.sh
sed -i 's#^mkdir -p \./#mkdir -p /#; s#^mkdir -p \(usr\|etc\)#mkdir -p /\1#' $ST/install.sh
cat > $ST/README.txt <<'R'
Zig OS update (2026-12-05): App Store (Flathub) + Bluetooth panel + touchpad tap-to-click.
Keeps all files, accounts, Wi-Fi and settings. Includes everything from
zigos-bluetooth-touchpad.zpatch, so it can be installed with or without that one.
R
rm -f $OUT
mksquashfs $ST $OUT -comp zstd -Xcompression-level 19 -all-root -quiet
ls -la $OUT
