# How Zig OS finds updates

`zigos-update` (src/zupdate) asks GitHub for the newest release.

- `/etc/zigos/update-url`: `https://api.github.com/repos/Wolf-G88/Zig-OS/releases/latest`
  (GitHub's "latest" skips drafts and pre-releases).
- `/etc/zigos/release-tag`: the tag this build was made for, for example `v1.1`.
- `/etc/zigos/build-date`: the day the build was made (YYYY-MM-DD).
- A release is an update when its `tag_name` differs from `release-tag`
  (names are chosen by hand, so they are not compared by size) **and** it was
  published on or after `build-date`, so an older release that is still
  marked "latest" is never offered.
- The ISO is the release's `.iso` asset (one whose name starts with
  `/etc/zigos/update-asset`, default `zigos-universal`, if there is one,
  otherwise any `.iso`). The checksum comes from `<iso name>.sha256`, the only
  `.sha256` asset, or GitHub's own `digest` of the ISO.
- `zigos-update watch` checks two minutes after start-up and every 6 hours and
  writes `/run/zigos/update-available`, which shows "Update Zig OS" in the
  menu and in Settings.
- `zigos-update install` downloads, checks the SHA-256, loop-mounts the ISO and
  runs its `zigos-install --update`. `install --repair` does the same with the
  current release even when it is not newer (Settings > Repair Zig OS).
- The update keeps `/home`, `/root` (Firefox profile with saved passwords and
  sign-ins), accounts, Wi-Fi, time zone and settings. It replaces the system
  files and the boot files.

Unauthenticated GitHub API calls are limited to 60 per hour per IP address,
so the checker does not ask more often than every few hours.
