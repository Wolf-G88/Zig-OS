#!/bin/sh
set -e
cd "$(dirname "$0")"
INC=$(pkg-config --cflags-only-I webkit2gtk-4.1 gtk+-3.0 | tr " " "\n" | grep -v "^-I/usr/include/x86_64-linux-gnu$" | tr "\n" " ")
LIBS=$(pkg-config --libs-only-l webkit2gtk-4.1 gtk+-3.0)
mkdir -p out
python3 -m ziglang build-exe src/main.zig -OReleaseSmall -target x86_64-linux-gnu.2.39 -mcpu=x86_64_v2 -lc $INC $LIBS -L/usr/lib/x86_64-linux-gnu --name zweb -femit-bin=out/zweb -fstrip
ls -l out/zweb
