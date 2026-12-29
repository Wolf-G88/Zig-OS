# Zig OS desktop session (zigbox shell script, started by /etc/rc.d/50-desktop.sh)
mkdir -p /run/user/0 /run/udev /run/dbus /run/systemd/seats /run/systemd/sessions /run/systemd/users /run/systemd/machines
# optional add-ons (/opt/*/zigos-addon.conf boot=), e.g. the Game Store keeps its graphics driver
/usr/bin/zdesk --addons-boot
# virtual machine apps: the kvm driver loads when one opens /dev/kvm (zigbox modprobe), not at boot
grep -qwE 'vmx|svm' /proc/cpuinfo && mknod -m 660 /dev/kvm c 10 232
/usr/lib/systemd/systemd-udevd --daemon
udevadm trigger --action=add --type=subsystems
udevadm trigger --action=add --type=devices
udevadm settle --timeout=8
netwatch > /var/log/netwatch.log 2>&1 &
zigos-update watch > /var/log/zigos-update.log 2>&1 &
export XDG_RUNTIME_DIR=/run/user/0 LIBSEAT_BACKEND=builtin XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=ZigOS LANG=C.UTF-8 HOME=/root
# root session until seatd + device permissions are in place
export ZIGOS_SESSION_AS_ROOT=1
# zigos-desktop starts the chosen desktop (Settings > Personalize)
/usr/sbin/zlogin-session /usr/bin/bash /usr/bin/zigos-desktop
