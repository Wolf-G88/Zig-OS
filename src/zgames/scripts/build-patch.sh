#!/bin/bash
# Game Store add-on -> zigos-game-store.zpatch (squashfs: files/ + install.sh), for Zig OS Universal.
#   build-patch.sh OUT.zpatch BUNDLE ZDESK SESSION
# BUNDLE: Ubuntu 24.04 kmod + gpgv binaries and ubuntu-archive-keyring.gpg (from the debs)
# ZDESK:  zdesk built from src/zdesk (has the add-on hook), SESSION: the ISO's zdesk-session
set -euo pipefail
OUT=$1 BUNDLE=$2 ZDESK=$3 SESSION=$4
Z=$(cd "$(dirname "$0")/.." && pwd)
ST=$(mktemp -d)
O=$ST/files/opt/zigos-games
mkdir -p $O/bin $O/share $ST/files/usr/bin
install -m 755 $Z/store/zig-out/bin/zgames $O/bin/zgames
install -m 755 $Z/gpu/out/zigos-gpu $O/bin/zigos-gpu
install -m 755 $BUNDLE/kmod $BUNDLE/gpgv $O/bin/
# kmod picks its job from its name; copies, because the zigbox shell has no ln
install -m 755 $BUNDLE/kmod $O/bin/depmod
install -m 755 $BUNDLE/kmod $O/bin/modprobe
install -m 644 $BUNDLE/ubuntu-archive-keyring.gpg $Z/catalog/games.catalog $Z/../zstore/art/band.jpg $O/share/
# graphics card names: the vendors' sections of pci.ids (NVIDIA, AMD, Intel, VM adapters)
awk '/^[0-9a-f]{4}  /{keep = ($1=="10de"||$1=="1002"||$1=="8086"||$1=="1234"||$1=="15ad"||$1=="1af4"||$1=="1b36")} keep && !/^\t\t/' /usr/share/misc/pci.ids > $O/share/pci-gpu.ids
sed -n 's/^\[flatpak \(.*\)\]$/\1/p' $Z/catalog/games.catalog > $O/share/apps.list
cat > $O/zigos-addon.conf <<'C'
name=Game Store
exec=/opt/zigos-games/bin/zgames
boot=/opt/zigos-games/bin/zigos-gpu boot
runner=/opt/zigos-games/bin/zgames --run
apps=/opt/zigos-games/share/apps.list
C
install -m 755 $ZDESK $ST/files/usr/bin/zdesk.new
# start-up hook for add-ons, before devices start
sed 's|^/usr/lib/systemd/systemd-udevd --daemon$|# optional add-ons (/opt/*/zigos-addon.conf boot=)\n/usr/bin/zdesk --addons-boot\n&|' $SESSION > $ST/files/usr/bin/zdesk-session
grep -q -- '--addons-boot' $ST/files/usr/bin/zdesk-session
chmod 755 $ST/files/usr/bin/zdesk-session
# install.sh: one plain line per file (zigbox sh: no loops, no globs)
{
  echo "echo Installing the Zig OS Game Store..."
  echo "mkdir -p /opt/zigos-games/bin"
  echo "mkdir -p /opt/zigos-games/share"
  (cd $ST/files && find opt -type f | sort | sed 's#^\(.*\)$#cp /mnt/files/\1 /\1.new\nmv /\1.new /\1#')
  echo "cp /mnt/files/usr/bin/zdesk-session /usr/bin/zdesk-session"
  echo "cp /mnt/files/usr/bin/zdesk.new /usr/bin/zdesk.new"
  echo "mv /usr/bin/zdesk.new /usr/bin/zdesk"
  echo "sync"
  echo "echo"
  echo "echo Done. Restart the computer \(menu, Restart\). Then open the menu and click Game Store."
} > $ST/install.sh
cat > $ST/README.txt <<'R'
Zig OS Game Store (optional add-on for Zig OS Universal). Installs into /opt/zigos-games,
which Zig OS updates keep. Also updates the desktop so add-ons get a menu entry and a
start-up step. Keeps all files, accounts, Wi-Fi and settings.
R
rm -f $OUT
mksquashfs $ST $OUT -comp zstd -Xcompression-level 19 -all-root -quiet
rm -rf $ST
ls -la $OUT
