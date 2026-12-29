# Runs inside the session D-Bus: the sound service first (it starts pipewire, wireplumber and
# pipewire-pulse when a program first needs sound), then the desktop named by $1 (see zigos-desktop).
zigos-sound > /var/log/zigos-sound.log 2>&1 &
audio=$!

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
wait $audio # it stops the three sound programs before it ends
exit $code
