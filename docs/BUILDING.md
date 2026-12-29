# Building Zig OS (universal edition)

Zig OS is a trimmed userland written in Zig on top of a stock, signed
Ubuntu Linux kernel. The ISO is built on an Ubuntu 24.04 x86-64 machine.

> Status: the build scripts still assume the developer's working folder
> (`~/zigos/...`) and an earlier "milestone" root tree as their starting
> point. Turning them into a one-command build from a fresh clone is
> planned. The steps below describe how the pieces fit together.

## Layout

| Folder | What it is |
|---|---|
| `src/zigbox` | init, shell and core tools in one static Zig binary (no libc); also the module loader (`coldplug`, `modprobe`), `netwatch` (auto cable/phone tethering) and the live-media finder |
| `src/zdesk` | the desktop: Wayland compositor (wlroots), dock, top-right menu, desktop icons, right-click menus, minimize, Wi-Fi/Bluetooth/Drivers panels, on-screen keyboard, battery meter and lid/power handling, screenshot tool |
| `src/zadmin` | installer, updater, accounts, `zoo`/`sudo` |
| `src/zsettings` | Settings app (GTK3): Personalize, Display, Sound, Network, Bluetooth, Drivers, Power & battery, Fonts, Date & time, Accounts, Update, About |
| `src/zcamera` | Camera app (GTK3 + GStreamer): photos and videos |
| `src/zterm` | Terminal (GTK3 + VTE): right-click Copy/Paste, Ctrl+V |
| `src/zedit` | Text Editor (GtkSourceView): opens .txt and other text files |
| `src/zupdater` | window that installs a `.zpatch`, repairs/updates from the USB stick, or runs the online update/repair |
| `src/zupdate` | `zigos-update`: checks GitHub Releases for a newer build, downloads and verifies it (see UPDATES.md) |
| `src/zigos-drivers` | finds hardware that needs firmware and downloads it (Drivers panel helper) |
| `src/den-task-manager` | Den Task Manager, Wolf's own app (MIT, version 0.1.2 from its own repository). `-Dzigos=true` leaves out the Maximize button and opens folders in Files |
| `src/zdesk/zigos-desktop.sh` | runs the desktop chosen in Settings > Personalize: zdesk (default) or Den Penthouse Room, and goes back to zdesk when Room is logged out of or fails |
| `src/zigos-sound` | sound service: starts PipeWire, WirePlumber and pipewire-pulse when a program first needs sound or a microphone, or when a Bluetooth device is paired. `build/universal/wireplumber-wait.patch` makes WirePlumber let that first program wait for the speakers |
| `build/universal/scripts/den-apps.sh` | builds Den Penthouse, Den Text Editor and Den Penthouse Room from their own repositories (fixed commits) and adds them to the image |
| `src/zfiles`, `src/zmount` | file manager and drive mounting helper |
| `src/zweb` | small WebKitGTK browser |
| `src/zstore` | App Store (Flathub via Flatpak) |
| `src/zgames` | Game Store add-on (optional, not on the ISO): GPU driver setup (`zigos-gpu`) and the game catalog; see its README |
| `build/base` | scripts that assemble the base root tree from Ubuntu packages, plus kernel config fragments from the earlier custom-kernel builds |
| `build/universal/scripts` | the universal ISO build: `remaster.sh` (V1.1 and later), `build-universal.sh` (from scratch) |
| `build/universal/tools` | `zbuild`, the build's helper program: firmware picker, module dependencies, art conversion |
| `art/` | Wolf's artwork (not GPL, see NOTICE) |

## Tools

- Zig 0.15.2 (from ziglang.org; put `zig` on PATH)
- Ubuntu 24.04 packages: `build-essential squashfs-tools xorriso isolinux syslinux-utils mtools dosfstools zstd cpio kmod`
- Dev headers for the GUI programs: `libwlroots-dev (0.17) libwayland-dev libxkbcommon-dev libpixman-1-dev libdrm-dev libgtk-3-dev libwebkit2gtk-4.1-dev libcurl4-gnutls-dev libvte-2.91-dev libgtksourceview-4-dev libflatpak-dev libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev`
- For Den Penthouse Room (`den-apps.sh`): `git meson ninja-build python3 pkg-config libegl-dev libgles-dev libgbm-dev libudev-dev libseat-dev libinput-dev hwdata libexpat1-dev libffi-dev libxml2-dev libxcb1-dev libxcb-composite0-dev libxcb-ewmh-dev libxcb-icccm4-dev libxcb-render0-dev libxcb-res0-dev libxcb-xfixes0-dev wayland-protocols xwayland libglib2.0-bin`
- `qemu-system-x86 ovmf` for testing

## Building single programs

```sh
cd src/zigbox  && zig build --release=small     # zig-out/bin/zigbox
cd src/zadmin  && zig build --release=small     # zig-out/bin/zadmin, zoo
cd src/zdesk   && sh build.sh                    # ../out/zdesk
cd src/zfiles  && zig build --release=small
cd src/zstore  && zig build --release=small
cd src/zsettings && zig build --release=safe
cd src/zcamera   && zig build --release=safe
cd src/zterm && zig build --release=small   # also zedit, zupdater
cd build/universal/tools && zig build --release=safe   # zbuild (build machine only)
cd src/zigos-sound && zig build-exe main.zig -O ReleaseSmall -target x86_64-linux-musl -femit-bin=zigos-sound
cd src/zupdate   && zig build-exe src/main.zig -O ReleaseSmall -target x86_64-linux-musl -femit-bin=zigos-update
```

(Zig 0.15: use `--release=small`, not `-Doptimize=...`.)

## Building the ISO (V1.1 and later: remaster)

The original build inputs below were lost, so releases from V1.1 on are made by
rebuilding the universal-8 ISO with the current programs:

```sh
ZIGOS_TAG=v1.6 ZIGOS_VERSION="Universal V1.6" build/universal/scripts/remaster.sh zigos-universal-8.iso zigos-universal-v1.6.iso
```

It builds every Zig program, replaces them in the image, adds the Yaru icon
theme, SVG icon support, the Den apps, extra firmware (AMD graphics, Atheros USB, Marvell
Wi-Fi), disk drivers for the start-up image (Intel VMD/RST, UFS, RAID/VM
controllers) and shim's fallback loader, writes the version files and packs
the ISO plus its `.sha256`. `ZIGOS_TAG` must be the tag the release will get.
The graphics drivers come from `mesa.sh` (needs `deb-src` lines and `apt-get build-dep mesa`, about
10 minutes, once); set `ZIGOS_MESA` to a file it built earlier to skip that.

## Building the ISO from scratch (universal 1-8)

1. Kernel: `apt-get download linux-image-7.0.0-44-generic linux-modules-7.0.0-44-generic`
   and unpack them; the build prunes server-only modules and repairs module
   dependencies (`zbuild fix-mod-deps`, `zbuild initrd-mods`).
2. Firmware: Ubuntu's split `linux-firmware-*` packages and
   `firmware-sof-signed`, filtered by `zbuild pick-firmware`.
3. Secure Boot: Ubuntu's `shim-signed` and `grub-efi-amd64-signed`.
4. Base root tree: `build/base/mkroot.sh` (Ubuntu runtime libraries, Firefox,
   Mesa, fonts, trimmed).
5. Art: `zbuild art art/ <out>` converts Wolf's PNGs to the
   desktop's raw formats; the build also expects `settings-background.jpg` (from
   `art/settings-background.png`) and `wallpaper-wolf.jpg` (from `art/wallpaper.png`) there.
6. `ZIGOS_VERSION=v2026.12.06 build/universal/scripts/build-universal.sh`
   produces `zigos-universal.iso` (hybrid: USB stick, Ventoy, CD-R; BIOS and
   UEFI with Secure Boot on).

## Testing

Boot the ISO in QEMU, with BIOS and with UEFI (OVMF), and click through the
desktop. Always test the real user flow (Wi-Fi, sound,
install, update) before a release.

## Forks

The code is GPL-3.0. If you publish a modified build, give it another name
and replace the Zig OS logo and art (see NOTICE).
