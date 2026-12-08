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
| `src/zupdate` | `zigos-update`: checks GitHub Releases for a newer build, downloads and verifies it (see UPDATES.md) |
| `src/zigos-drivers` | finds hardware that needs firmware and downloads it (Drivers panel helper) |
| `src/zfiles`, `src/zmount` | file manager and drive mounting helper |
| `src/zweb` | small WebKitGTK browser |
| `src/zstore` | App Store (Flathub via Flatpak) |
| `src/zgames` | Game Store add-on (optional, not on the ISO): GPU driver setup (`zigos-gpu`) and the game catalog; see its README |
| `build/base` | scripts that assemble the base root tree from Ubuntu packages, plus kernel config fragments from the earlier custom-kernel builds |
| `build/universal/scripts` | the universal ISO build (`build-universal.sh`), firmware picker, module pruning, art conversion, QEMU test driver |
| `art/` | Wolf's artwork (not GPL, see NOTICE) |

## Tools

- Zig 0.15.2 (`pip install ziglang==0.15.2` works; put its `zig` on PATH)
- Ubuntu 24.04 packages: `build-essential squashfs-tools xorriso isolinux syslinux-utils mtools dosfstools zstd cpio python3-pil kmod`
- Dev headers for the GUI programs: `libwlroots-0.17-dev libwayland-dev libxkbcommon-dev libpixman-1-dev libdrm-dev libgtk-3-dev libwebkit2gtk-4.1-dev libcurl4-gnutls-dev`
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
cd src/zupdate   && zig build-exe src/main.zig -O ReleaseSmall -target x86_64-linux-musl -femit-bin=zigos-update
```

(Zig 0.15: use `--release=small`, not `-Doptimize=...`.)

## Building the ISO

1. Kernel: `apt-get download linux-image-7.0.0-44-generic linux-modules-7.0.0-44-generic`
   and unpack them; the build prunes server-only modules and repairs module
   dependencies (`fix-mod-deps.py`, `initrd-mods.py`).
2. Firmware: Ubuntu's split `linux-firmware-*` packages and
   `firmware-sof-signed`, filtered by `pick-firmware.py`.
3. Secure Boot: Ubuntu's `shim-signed` and `grub-efi-amd64-signed`.
4. Base root tree: `build/base/mkroot.sh` (Ubuntu runtime libraries, Firefox,
   Mesa, fonts, trimmed).
5. Art: `python3 build/universal/scripts/art.py art/ <out>` converts Wolf's PNGs to the
   desktop's raw formats; the build also expects `settings-background.jpg` (from
   `art/settings-background.png`) and `wallpaper-wolf.jpg` (from `art/wallpaper.png`) there.
6. `ZIGOS_VERSION=v2026.12.06 build/universal/scripts/build-universal.sh`
   produces `zigos-universal.iso` (hybrid: USB stick, Ventoy, CD-R; BIOS and
   UEFI with Secure Boot on).

## Testing

`build/universal/scripts/qtest.py` boots the ISO in QEMU (BIOS or UEFI) and
clicks through the desktop. Always test the real user flow (Wi-Fi, sound,
install, update) before a release.

## Forks

The code is GPL-3.0. If you publish a modified build, give it another name
and replace the Zig OS logo and art (see NOTICE).
