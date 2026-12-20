# Zig OS desktop session (zigbox shell script, started by /etc/rc.d/50-desktop.sh)
mkdir -p /run/user/0 /run/udev /run/dbus /run/systemd/seats /run/systemd/sessions /run/systemd/users /run/systemd/machines
# optional add-ons (/opt/*/zigos-addon.conf boot=), e.g. the Game Store keeps its graphics driver
/usr/bin/zdesk --addons-boot
/usr/lib/systemd/systemd-udevd --daemon
udevadm trigger --action=add --type=subsystems
udevadm trigger --action=add --type=devices
udevadm settle --timeout=8
export XDG_RUNTIME_DIR=/run/user/0 LIBSEAT_BACKEND=builtin XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=ZigOS LANG=C.UTF-8 HOME=/root
# root session until seatd + device permissions are in place
export ZIGOS_SESSION_AS_ROOT=1
/usr/sbin/zlogin-session /usr/bin/dbus-run-session -- sh /usr/bin/zdesk-inner
