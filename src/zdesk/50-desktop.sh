# Start the desktop in the background; the text shell stays on tty2 (Ctrl+Alt+F2).
sh /usr/bin/zdesk-session > /var/log/desktop.log 2>&1 &
