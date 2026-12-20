# Zig OS

A lightweight desktop OS with a trimmed Linux kernel and a userland written in Zig.
Clean, simple, and built to run well on older and low-end laptops.

- Full windowed desktop with a dock, right-click menus and Settings
- Firefox, file manager, App Store (Flathub)
- Wi-Fi, Bluetooth, sound and drivers detected automatically
- Boots from USB (Ventoy works) on BIOS and UEFI, and fits on a CD-R

## Download
See the [Releases page](https://github.com/Wolf-G88/Zig-OS/releases). Each ISO has a `.sha256` file to check the download.

## Installing
Read [docs/INSTALLING.md](docs/INSTALLING.md) first. In short:

- Installing **erases the whole drive** you pick.
- **Dual boot is not available at this time.**
- If the computer will not start Zig OS, **Secure Boot may need to be turned off** in the firmware setup.
- Safe mode and repair (keeps your files) are described there too.

## Building from source
See [docs/BUILDING.md](docs/BUILDING.md). Release steps: [docs/RELEASING.md](docs/RELEASING.md).

## License
Code is GPL-3.0. The Zig OS name, logo and artwork belong to Wolf. See [NOTICE](NOTICE) and [THIRD-PARTY.md](THIRD-PARTY.md).
