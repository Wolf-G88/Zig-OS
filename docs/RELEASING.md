# How a Zig OS release goes out

Only the **universal edition** is released publicly. Releases live on the
GitHub **Releases** page: https://github.com/Wolf-G88/Zig-OS/releases

## Naming

- Tag and title use the simple version name: tag `v1.1`, title
  `Zig OS Universal V1.1`. (The first release used the date tag `v2026.12.06`.)
- **The tag must match the one built into the ISO** (`/etc/zigos/release-tag`,
  set with `ZIGOS_TAG` when building; capital or small `v` does not matter).
  If they differ, installed computers would keep offering the same release
  as an update.
- Files attached to the release (any names, as long as they end like this):
  - one `.iso` (must stay under 700 MB so it fits a CD-R)
  - its checksum `<iso name>.sha256` (one line, `sha256sum` format). If it is
    missing, the updater uses the checksum GitHub shows for the ISO.

## Steps

1. Build the ISO (see BUILDING.md) and test it on real hardware from a
   Ventoy stick and a plain USB stick, BIOS and UEFI.
2. On GitHub: **Releases -> Draft a new release**, type the tag (for example
   `v1.1`), target `main`, title `Zig OS Universal V1.1`, write what's new in
   plain words, attach the ISO and the `.sha256`, then **Publish**.
3. The "Release checksums" action runs by itself and checks the `.sha256`.

Installed Zig OS computers see the new release the next time they check for
updates (see UPDATES.md). Use "Set as a pre-release" for test builds: the
update checker ignores pre-releases.
