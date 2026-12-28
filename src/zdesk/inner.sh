# Runs inside the session D-Bus: audio first (Firefox needs a PulseAudio server), then the desktop
# named by $1 (see zigos-desktop).
mkdir -p /run/systemd/seats # see below
pipewire > /var/log/pipewire.log 2>&1 &
audio=$!
sleep 1
wireplumber > /var/log/wireplumber.log 2>&1 &
wp=$!
audio="$audio $wp"
pipewire-pulse > /var/log/pipewire-pulse.log 2>&1 &
audio="$audio $!"

# the folders both desktops list (Files makes them too)
mkdir -p "$HOME"/{Desktop,Documents,Downloads,Music,Pictures,Videos}

# In Room, Den Penthouse and Den Text Editor open folders and text; the original desktop gets its
# own programs back. A person who made them the default (or not) by hand is left alone.
mark=$HOME/.config/zigos/den-look
for app in penthouse den-text-editor; do
    if [ "$1" = den-room ]; then
        if [ ! -e "$mark-$app" ] && ! grep -qs '^state=on' "$HOME/.config/$app/integration"; then
            "$app" --setup && : > "$mark-$app"
        fi
    elif [ -e "$mark-$app" ]; then
        "$app" --unsetup
        rm -f "$mark-$app"
    fi
done

case $1 in
den-room)
    # Room minds the power button and the lid itself when there is no logind, which it tells by this
    # folder. Zig OS has it only for WirePlumber, which wants it while it starts (Bluetooth sound).
    for _ in {1..30}; do
        ls -l "/proc/$wp/fd" 2>/dev/null | grep -q inotify && break
        sleep 0.1
    done
    sleep 0.2
    rmdir /run/systemd/seats
    /usr/bin/den-room-session
    ;;
*) /usr/bin/zdesk ;;
esac
code=$?
kill $audio 2>/dev/null
exit $code
