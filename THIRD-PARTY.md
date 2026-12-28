# Third-party software in Zig OS

Zig OS's own code (zigbox, zdesk, zsettings, zadmin, zfiles, zmount, zweb,
zstore, zigos-drivers and the build scripts) is GPL-3.0, see LICENSE.

`src/den-task-manager` is Wolf's Den Task Manager, under the MIT license in its
own folder (with the stb headers by Sean Barrett, MIT or public domain).

The image also has Wolf's Den Penthouse, Den Text Editor and Den Penthouse Room,
MIT, built unchanged from their own repositories (the commits are in
`build/universal/scripts/den-apps.sh`). Their notices, and those of what they
build in (stb; wlroots and libdisplay-info in Room), are in the image under
`/usr/share/doc`. The Wolf Tech and Den names and logos are not MIT and stay
Wolf's.

A Zig OS image also contains software written by other projects. Each part
keeps its own license and its own trademarks; Zig OS does not relicense
them. Most of these come unmodified from Ubuntu 24.04 ("noble") and newer
Ubuntu packages, and the exact package list and versions of each release are
attached to that release as `packages.txt`.

| Component | Where it comes from | License |
|---|---|---|
| Linux kernel 7.0 (signed HWE kernel + modules) | Ubuntu `linux-image-7.0.0-44-generic`, `linux-modules-*` | GPL-2.0 |
| linux-firmware (Wi-Fi, Bluetooth, graphics, audio firmware) | Ubuntu `linux-firmware-*`, `firmware-sof-signed`; more fetched on demand from git.kernel.org by the Drivers panel | Various redistributable licenses, see `/usr/lib/firmware/WHENCE` and `LICENCE.*` in the image |
| shim (UEFI Secure Boot loader, signed) | Ubuntu `shim-signed` | BSD-2-Clause |
| GRUB 2 (signed EFI binary) | Ubuntu `grub-efi-amd64-signed` | GPL-3.0-or-later |
| SYSLINUX / ISOLINUX / EXTLINUX | Ubuntu `syslinux`, `isolinux`, `extlinux` | GPL-2.0-or-later |
| Mozilla Firefox | Mozilla's official Linux release build (via conda-forge), updater and crash reporter removed, settings added through Firefox's own `distribution/` policies | MPL-2.0. "Firefox" and the Firefox logo are trademarks of the Mozilla Foundation |
| Mesa 25.2.8 (OpenGL graphics drivers: iris, crocus, virgl, softpipe) | built by `build/universal/scripts/mesa.sh` from Ubuntu's `mesa` source package, unchanged | MIT and others |
| wlroots, Wayland, libxkbcommon, pixman, libdrm | Ubuntu | MIT |
| Xwayland | Ubuntu `xwayland` | MIT/X11 |
| GTK 3, GLib, Pango, Cairo, GDK-Pixbuf | Ubuntu | LGPL-2.1-or-later (Cairo: LGPL-2.1 / MPL-1.1) |
| WebKitGTK (used by the zweb browser) | Ubuntu `libwebkit2gtk-4.1-0` | LGPL-2.1 / BSD-2-Clause |
| BlueZ (Bluetooth) | Ubuntu `bluez` | GPL-2.0-or-later |
| wpa_supplicant (Wi-Fi) | Ubuntu `wpasupplicant` | BSD-3-Clause |
| PipeWire, WirePlumber | Ubuntu | MIT |
| ALSA library, ALSA UCM profiles | Ubuntu `libasound2`, `alsa-ucm-conf` | LGPL-2.1 / BSD-3-Clause |
| udev (from systemd) | Ubuntu `udev` | GPL-2.0 / LGPL-2.1 |
| D-Bus | Ubuntu | AFL-2.1 / GPL-2.0 |
| Flatpak, OSTree, xdg-desktop-portal | Ubuntu | LGPL-2.1-or-later |
| GParted, parted | Ubuntu | GPL-2.0-or-later / GPL-3.0-or-later |
| e2fsprogs 1.47.0 (mke2fs) | Ubuntu source, rebuilt static with `zig cc` (one-line musl fix in `lib/blkid/llseek.c`) | GPL-2.0 |
| dosfstools 4.2 (mkfs.fat) | Ubuntu source, rebuilt static with `zig cc` | GPL-3.0-or-later |
| ntfs-3g, exfatprogs | Ubuntu | GPL-2.0-or-later |
| curl / libcurl | Ubuntu | curl license (MIT-style) |
| GnuTLS, Nettle | Ubuntu | LGPL-2.1-or-later / LGPL-3.0-or-later |
| GStreamer + plugins (video in the web browser) | Ubuntu | LGPL-2.1-or-later |
| FFmpeg 6.1.1 (libavcodec etc., audio/video decoders for Firefox and ZWeb: AAC, MP3, H.264, HEVC, VP8/9, Opus...) | Ubuntu source, rebuilt as a small LGPL-only shared build, see build/universal/codecs/BUILD.txt | LGPL-2.1-or-later |
| gst-libav 1.24.1 | Ubuntu source, rebuilt against that FFmpeg (one-line path change) | LGPL-2.1-or-later |
| squashfs-tools, zstd | build tools / Ubuntu | GPL-2.0 / BSD-3-Clause |
| pci.ids | Ubuntu `pci.ids` | GPL-2.0-or-later or BSD-3-Clause |
| tzdata | Ubuntu | Public domain |
| Fonts: DejaVu | Ubuntu `fonts-dejavu-core` | Bitstream Vera license (free) |
| Fonts: Liberation, Carlito, Caladea, Noto (incl. Noto Color Emoji) | Ubuntu | SIL Open Font License 1.1 (some Apache-2.0) |
| Adwaita and hicolor icon themes | Ubuntu | LGPL-3.0 / CC BY-SA 3.0 |
| GNU C library, libstdc++ and other runtime libraries | Ubuntu | LGPL-2.1 / GPL-3.0 with runtime exception |
| Zig compiler (build tool only, not in the image) | ziglang.org via PyPI `ziglang` | MIT |

Some of these decoders (for example H.264, HEVC and AAC) cover formats that are patented in some countries. Zig OS includes only decoders, as most Linux distributions do; whether a patent license is needed where you live is your own responsibility.

Apps installed later from Flathub through the App Store are not part of Zig
OS; each comes with its own license.

## Source code for GPL and LGPL parts

Zig OS's own source is in this repository. For every GPL or LGPL program in
a Zig OS release that was taken from Ubuntu, the matching source package is
available from the Ubuntu archive (`apt-get source <package>=<version>`, or
https://launchpad.net/ubuntu/+source/<package>). Versions are in that
release's `packages.txt`.

In addition, for at least three years after each release, anyone can ask for
a copy of the complete corresponding source of any GPL/LGPL component in that
release by opening an issue on https://github.com/Wolf-G88/Zig-OS, and it
will be provided at no more than the cost of delivering it.
