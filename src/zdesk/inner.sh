# Runs inside the session D-Bus: audio first (Firefox needs a PulseAudio server), then the desktop
# named by $1 (see zigos-desktop).
pipewire > /var/log/pipewire.log 2>&1 &
audio=$!
sleep 1
wireplumber > /var/log/wireplumber.log 2>&1 &
audio="$audio $!"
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
den-room) /usr/bin/den-room-session ;;
*) /usr/bin/zdesk ;;
esac
code=$?
kill $audio 2>/dev/null
exit $code
