# Runs inside the session D-Bus: audio first (Firefox needs a PulseAudio server), then the desktop.
pipewire > /var/log/pipewire.log 2>&1 &
sleep 1
wireplumber > /var/log/wireplumber.log 2>&1 &
pipewire-pulse > /var/log/pipewire-pulse.log 2>&1 &
/usr/bin/zdesk
