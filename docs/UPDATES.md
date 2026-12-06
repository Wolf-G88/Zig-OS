# How Zig OS finds updates

The updater on an installed Zig OS asks GitHub for the newest release.

- `/etc/zigos/update-url` holds:
  `https://api.github.com/repos/Wolf-G88/Zig-OS/releases/latest`
  (GitHub's "latest" skips drafts and pre-releases.)
- `/etc/zigos/version` holds the tag of the running build, for example `v2026.12.06`.
- The checker reads `tag_name` from the JSON answer. If it differs from
  `/etc/zigos/version`, it looks in `assets[]` for
  `zigos-universal-<tag_name>.iso` and `.iso.sha256` and takes their
  `browser_download_url`, then writes `/run/zigos/update-available`, which
  makes "Update Zig OS" appear in the menu and in Settings.
- The download is checked against the `.sha256` before anything is changed.
  The update keeps `/home` and the user's settings.

Direct download links also work without the API:
`https://github.com/Wolf-G88/Zig-OS/releases/latest/download/zigos-universal-<tag>.iso`
(the file name contains the tag, so the API answer is the reliable way to
find it).

Unauthenticated GitHub API calls are limited to 60 per hour per IP address,
so the checker should not ask more than about once a day.
