#!/bin/bash
# Mesa graphics drivers for Zig OS: iris (Intel 2014 and newer), crocus (Intel 2006 to 2013),
# virgl (QEMU) and softpipe (no driver), without LLVM.
#
#   mesa.sh OUT.tar.zst      build from Ubuntu's source package (about 10 minutes on 4 cores)
#
# OUT holds usr/lib/x86_64-linux-gnu/{libgallium-*.so,libEGL_mesa.so.0*,libgbm.so.1*,gbm/dri_gbm.so}.
# Unpack it over the root file system. A newer Mesa version leaves the old libgallium-*.so behind:
# delete that one.
#
# Needs deb-src lines in the apt sources and `apt-get build-dep mesa`. mesa_clc is built first,
# with LLVM, because iris and crocus need it on the build computer; it isn't shipped.
set -euo pipefail
OUT=$(realpath -m "$1")
VER=25.2.8-0ubuntu0.24.04.5
W=${WORK:-$(mktemp -d)}
mkdir -p "$W"; cd "$W"
[ -d "mesa-${VER%%-*}" ] || apt-get source -qq "mesa=$VER"
cd "mesa-${VER%%-*}"

off="-Dvulkan-drivers= -Dglx=disabled -Dgles1=disabled -Dbuildtype=release"
if [ ! -x "$W/clc/bin/mesa_clc" ]; then
    # shellcheck disable=SC2086
    meson setup "$W/b-clc" $off -Dprefix="$W/clc" -Dgallium-drivers= -Dplatforms= -Degl=disabled \
        -Dgbm=disabled -Dopengl=false -Dgles2=disabled -Dllvm=enabled -Dmesa-clc=enabled \
        -Dinstall-mesa-clc=true -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true
    ninja -C "$W/b-clc" install
fi
export PATH=$W/clc/bin:$PATH
# lmsensors, gallium-va: off, or Mesa picks them up from the build computer and then needs
# libraries that Zig OS doesn't have
# shellcheck disable=SC2086
meson setup "$W/b" $off -Dprefix=/usr -Dlibdir=lib/x86_64-linux-gnu -Dllvm=disabled \
    -Dgallium-drivers=iris,crocus,softpipe,virgl -Dplatforms=wayland -Dglvnd=enabled \
    -Dgles2=enabled -Dgbm=enabled -Dmesa-clc=system -Dprecomp-compiler=system -Db_ndebug=true \
    -Dlmsensors=disabled -Dgallium-va=disabled -Dvideo-codecs=
ninja -C "$W/b"
DESTDIR=$W/i ninja -C "$W/b" install >/dev/null
L=usr/lib/x86_64-linux-gnu
strip "$W/i/$L"/libgallium-*.so "$W/i/$L"/lib{EGL_mesa,gbm}.so.*.*.* "$W/i/$L/gbm/dri_gbm.so"
cd "$W/i"
if readelf -d $L/libgallium-*.so | grep -E 'NEEDED.*(LLVM|sensors|libva)'; then
    echo "mesa.sh: Mesa needs a library that Zig OS doesn't have" >&2
    exit 1
fi
tar --sort=name --owner=0 --group=0 --mtime=@0 -cf - $L/libgallium-*.so $L/libEGL_mesa.so.0* \
    $L/libgbm.so.1* $L/gbm/dri_gbm.so | zstd -19 -q -f -o "$OUT"
sha256sum "$OUT"
