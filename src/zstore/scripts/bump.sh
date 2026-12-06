#!/bin/sh
# Publish Test Notes 1.1 in the local test repo (simulates an app update on Flathub)
cd /root/mock && export GNUPGHOME=/root/mock/gnupg
/usr/bin/python3 -I /root/scripts/mkapps.py repo $(cat keyid) /root/mock/apps org.zigos.TestNotes ${1:-1.1} >/dev/null 2>&1
flatpak build-update-repo --gpg-sign=$(cat keyid) repo >/dev/null 2>&1
echo bumped
