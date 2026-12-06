# How a Zig OS release goes out

Only the **universal edition** is released publicly. Releases live on the
GitHub **Releases** page: https://github.com/Wolf-G88/Zig-OS/releases

## Naming

- Tag: `vYYYY.MM.DD` (date of the build), for example `v2026.12.06`.
  A second release on the same day gets `-2`, `-3`: `v2026.12.06-2`.
- Release title: `Zig OS YYYY.MM.DD`
- Files attached to the release:
  - `zigos-universal-<tag>.iso` (for example `zigos-universal-v2026.12.06.iso`), must stay under 700 MB so it fits a CD-R
  - `zigos-universal-<tag>.iso.sha256` (one line, `sha256sum` format)
  - `packages.txt` (Ubuntu packages and versions inside the image, for the license notes)

GitHub allows files up to 2 GB per release asset, so the ISO fits.

## Steps

1. Build the ISO from the `main` branch (see BUILDING.md), with
   `ZIGOS_VERSION=<tag>` so the image knows its own version
   (written to `/etc/zigos/version`).
2. Test it on real hardware (HP Stream, Acer) from a Ventoy stick and a
   plain USB stick, BIOS and UEFI.
3. Make the checksum: `sha256sum zigos-universal-<tag>.iso > zigos-universal-<tag>.iso.sha256`
4. On GitHub: **Releases -> Draft a new release**, type the new tag,
   target `main`, title `Zig OS <date>`, write what's new in plain words,
   attach the ISO, the `.sha256` and `packages.txt`, then **Publish**.
5. The "Release checksums" action runs by itself. It checks the `.sha256`
   (or makes one if it was forgotten). A green tick means the download is good.

Installed Zig OS computers will see the new release the next time they
check for updates (see UPDATES.md).

Only publish as a normal release when it is ready for everyone. Use
"Set as a pre-release" for test builds: the update checker ignores
pre-releases.
