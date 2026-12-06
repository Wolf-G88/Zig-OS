#!/bin/sh
# Resolve + fetch + unpack the Ubuntu runtime libs for the desktop into desk2/root.
# Inputs: base list below + every /mnt/project-files/zig-os/*/deps.txt. Ubuntu Mesa/LLVM is
# excluded (mesa-iris overlay replaces it), as are packaging/systemd/perl/python leftovers.
set -e
D=$HOME/zigos/desk2; mkdir -p "$D/debs"; cd "$D"
BASE="foot libwlroots12t64 udev dbus-daemon dbus-bin fonts-dejavu-core fontconfig xkb-data libinput10 libseat1 libc-bin"
EXTRA=$(cat /mnt/project-files/zig-os/*/deps.txt | grep -v '^#' | tr -s ' \n' ' ')
: > /tmp/empty-status   # resolve as if nothing were installed (first alternative wins)
apt-get -s install --no-install-recommends -o Dir::State::status=/tmp/empty-status $BASE $EXTRA 2>&1 | awk '/^Inst /{print $2}' | sort -u > all.txt
grep -vE '^(libllvm|mesa-|libgl1-mesa|libegl-mesa|libgbm|libglx-mesa|libgl1-amber|perl|python|systemd$|systemd-|libpam|debconf|dpkg|adduser|init-system|lsb-base|passwd|procps|readline-common|libsystemd-shared|dconf|libgtk-4|gtk-update|ubuntu|apparmor$|openssl$|tzdata|libdecor|x11-common|coreutils|bash$|dash$|sed$|grep$|tar$|gzip$|util-linux|login$|zenity|libnotify-bin|bubblewrap|xdg-|xserver|cdebconf|libnewt|libslang|whiptail|iso-codes|humanity-icon-theme|libtext-iconv-perl|gstreamer1.0-plugins-(good|bad|ugly)|gstreamer1.0-libav)' all.txt > want.txt
cd debs; apt-get download $(cat ../want.txt) >/dev/null 2>../dl.err || true; cd ..
for p in $(cat want.txt); do ls debs/${p}_*.deb >/dev/null 2>&1 || echo "MISSING $p"; done
rm -rf root; mkdir root
for d in debs/*.deb; do p=$(basename $d | cut -d_ -f1); grep -qx "$p" want.txt && dpkg-deb -x $d root 2>/dev/null; done
: > links.tsv
for d in debs/*.deb; do p=$(basename $d | cut -d_ -f1); grep -qx "$p" want.txt || continue
  dpkg-deb -c $d | awk '$1 ~ /^l/ {n=index($0," -> "); s=substr($0,1,n-1); sub(/.* \.\//,"/",s); print s "\t" substr($0,n+4)}' >> links.tsv; done
while IFS="$(printf '\t')" read -r p t; do f="root$p"; if [ -f "$f" ] && [ ! -L "$f" ]; then rm -f "$f"; ln -s "$t" "$f"; fi; done < links.tsv
wc -l want.txt; du -sh root
