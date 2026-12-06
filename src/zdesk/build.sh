#!/bin/sh
# Build zdesk -> ../out/zdesk
set -e
cd "$(dirname "$0")"
export PATH=$HOME/zigos/dl/zig/ziglang:$PATH
zig build-exe src/main.zig -femit-bin=../out/zdesk -target x86_64-linux-gnu.2.39 -O ${OPT:-ReleaseSafe} \
  -lc -lwlroots -lwayland-server -lxkbcommon -lpixman-1 \
  -I/usr/include/pixman-1 -I/usr/include/libdrm -I/usr/include/wlroots -Iproto \
  -I/usr/include -I/usr/include/x86_64-linux-gnu -L/usr/lib/x86_64-linux-gnu
