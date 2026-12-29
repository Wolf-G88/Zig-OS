#!/bin/bash
# zigos-desktop: runs the desktop the person chose and brings one back when it ends.
#
#   zigos-desktop            the session loop (started by zdesk-session)
#   zigos-desktop --switch   change to the chosen desktop now (Settings > Personalize)
#
# The choice is one word in ~/.config/zigos/desktop-choice: original (zdesk) or den-room.
# Without that file, in safe mode, and whenever Den Penthouse Room fails, it is the original.
conf=${HOME:=/root}/.config/zigos
run=/run/zigos
room=/usr/bin/den-room-session
mkdir -p "$run" "$conf"

choice() {
    local d=
    read -r d 2>/dev/null <"$conf/desktop-choice"
    if [ "$d" = den-room ] && [ -x "$room" ] && ! grep -q ZIGOS_SAFE=1 /proc/cmdline; then echo den-room; else echo original; fi
}

if [ "$1" = --switch ]; then
    : >"$run/desktop-switch"
    if [ "$(cat "$run/desktop" 2>/dev/null)" = den-room ]; then
        exec pkill -TERM -x den-room
    fi
    echo quit >"$run/zdesk-cmd"
    exec kill -USR1 "$(cat "$run/zdesk.pid")"
fi

next=$(choice)
fast=0
soft=
while :; do
    echo "$next" >"$run/desktop"
    rm -f "$run/desktop-switch"
    began=$SECONDS
    # Twice in a row soon after starting: perhaps the graphics driver, so the original draws with
    # the processor until the next start of the PC. Room does the same by itself.
    if [ $fast -eq 2 ]; then
        echo "zigos-desktop: trying without the graphics driver"
        soft="env WLR_RENDERER=pixman"
    fi
    pre=
    [ "$next" = den-room ] || pre=$soft
    # each desktop gets a session bus of its own, so nothing of the last one lingers on it
    $pre dbus-run-session -- bash /usr/bin/zdesk-inner "$next"
    code=$?
    unset ZDESK_AUTOSTART
    # zdesk's process number: after it ends, a signal to it could hit another program
    rm -f "$run/zdesk.pid" "$run/zdesk-cmd"
    echo "zigos-desktop: $next ended with $code after $((SECONDS - began)) s"

    if [ "$next" = den-room ]; then
        # 0 is logging out; anything else is Room giving up after several crashes
        if [ $code -ne 0 ]; then
            echo original >"$conf/desktop-choice"
            echo "Den Penthouse Room stopped working, so this is the original desktop again. You can choose Room again here." >"$run/desktop-note"
            export ZDESK_AUTOSTART="/usr/bin/zsettings --page personalize"
            next=original
        elif [ -e "$run/desktop-switch" ]; then
            next=$(choice)
        else
            next=original # logged out: the choice stays for the next start
        fi
    elif [ $code -eq 0 ]; then
        next=$(choice)
        fast=0
    else
        [ $((SECONDS - began)) -lt 60 ] || fast=0
        fast=$((fast + 1))
        if [ $fast -ge 5 ]; then
            echo "zigos-desktop: the desktop cannot start; see /var/log/desktop.log"
            exit 1
        fi
        sleep 1
    fi
done
