# Zig OS Game Store (optional add-on)

A game-only store for the universal edition. It is not part of the base ISO: it installs
as its own add-on into `/opt/zigos-games` (kept across Zig OS updates, like `/var`).
Everything people do in it is a click; nothing has to be typed.

Tabs: **Setup** (Set up my GPU), **Apps** (Steam, Discord, ProtonUp-Qt, Lutris, Heroic),
**Emulators** (PS1 and older, bring your own BIOS and games), **Capture** (OBS, GPU Screen
Recorder, mic noise filter), **News** (new releases, upcoming games, betas and playtests).

| Folder | What it is |
|---|---|
| `store/` | `zgames`: the store window (GTK3 + libflatpak + libcurl, same Flatpak engine as `src/zstore`) |
| `gpu/` | `zigos-gpu`: detects the graphics card(s) by PCI ID and installs the right driver |
| `catalog/` | `games.catalog` (what the store lists) and `catalog.zig` (reader + rule checker) |
| `scripts/build-patch.sh` | packs everything into `zigos-game-store.zpatch` |

## The store window (`zgames`)

```sh
cd src/zgames/store && zig build --release=safe && zig build test
```

- Tabs and apps come only from `games.catalog`; icons, descriptions and sizes from Flathub.
- Setup runs `zigos-gpu detect` / `setup` and shows its lines as a progress bar; a Restart
  button appears when the NVIDIA driver needs one.
- News fetches the catalog's feeds (Steam featured lists, itch.io RSS) with libcurl; a click
  opens the page in Firefox.
- `zgames --run APP-ID` starts a store app as the computer's normal account (from
  `/etc/zigos/user`): Steam and Lutris refuse to run as root, and the desktop session is
  root. The account gets the session's Wayland, PipeWire and Pulse sockets (hard links in
  its `/run/user/UID`), Xwayland's socket, and its own D-Bus session.
- Test hooks: `ZGAMES_CATALOG`, `ZGAMES_REPO_URL`, `ZGAMES_GPU`, `ZGAMES_ART`, `ZGAMES_CA`,
  `ZGAMES_TEST=1` (clicks through every tab, PNGs to `ZGAMES_TEST_DIR`).
  `store/scripts/mkgames.py` builds a local stand-in Flathub with every catalog app.

## How the add-on hooks into the desktop

`/opt/zigos-games/zigos-addon.conf` (read by zdesk, `src/zdesk/src/addons.zig`):
`name`/`exec` add "Game Store" to the app menu under App Store; `boot` runs at start-up
before devices start (`zdesk --addons-boot`, first line of the session); `runner` + `apps`
make "Your apps" and desktop shortcuts start these apps through `zgames --run`. Zig OS
updates keep `/opt`, so the add-on survives them.

## Set up my GPU (`zigos-gpu`)

```sh
cd src/zgames/gpu
zig build-exe src/main.zig -femit-bin=out/zigos-gpu -target x86_64-linux-gnu.2.39 -O ReleaseSafe \
  -lc -lcurl-gnutls -I/usr/include -I/usr/include/x86_64-linux-gnu -L/usr/lib/x86_64-linux-gnu
zig test src/main.zig -lc -lcurl-gnutls -I/usr/include -I/usr/include/x86_64-linux-gnu
```

The store runs it as admin and turns its output lines into a progress bar:

| Command | Does |
|---|---|
| `zigos-gpu detect` | `gpu\|slot\|vendor\|device\|name\|driver\|boot`, `plan\|nvidia\|...` or `plan\|mesa\|amd,intel` or `plan\|none`, `state\|...`, `online\|yes` |
| `zigos-gpu setup` | does the plan: `step\|n\|total\|text`, `dl\|done\|total\|what`, `info\|`, `warn\|`, then `done\|restart\|...`, `done\|ready\|...` or `error\|...` |
| `zigos-gpu boot` | at boot (`/opt/zigos-games/addon-boot`, run by the desktop before devices start): puts the NVIDIA driver back after a Zig OS update, or falls back to the open driver after a kernel change (`/run/zigos/gpu-needs-setup` tells the store to offer setup again) |
| `zigos-gpu nvidia-up` | udev helper: loads nvidia-modeset/drm/uvm and makes `/dev/nvidia*` |

**NVIDIA.** Zig OS runs Ubuntu's signed kernel, so it uses Ubuntu's own pre-built NVIDIA
modules, signed by Canonical (they load with Secure Boot on). The branch is picked like
`ubuntu-drivers` does: the newest `nvidia-driver-N[-open]` whose `Modaliases` list the card's
PCI ID and that has modules for the running kernel; the open modules when the card supports
them (GTX 16xx / RTX 20xx and newer). Maxwell/Pascal/Volta cards (GTX 750 to 1080 Ti) only
have NVIDIA's closed modules, which Ubuntu ships as object files: `zigos-gpu` links them on
the PC with Ubuntu's linker and the kernel's `objtool`, exactly as Ubuntu's installer does,
checks the result against Ubuntu's SHA256SUMS and appends Canonical's signature. Cards older
than that (GTX 600/700 Kepler) have no driver for today's kernels and get the Mesa path.

Security: Ubuntu's `InRelease` is checked with `gpgv` against Ubuntu's archive key, the
package lists against the signed checksums, and every `.deb` against the package lists.

Files: modules in `/usr/lib/modules/<kernel>/updates/zigos-gpu/` (a copy stays in
`/var/lib/zigos/gpu/<kernel>/` for after updates), GSP firmware in
`/var/lib/zigos/firmware/nvidia/<version>/`, `/etc/modprobe.d/zigos-gpu.conf` (blacklists
nouveau, `nvidia_drm modeset=1 fbdev=1`), `/etc/udev/rules.d/71-zigos-gpu.rules`,
state in `/var/lib/zigos/gpu/state`. Games are Flatpaks, so the user-space driver is
Flathub's matching `org.freedesktop.Platform.GL.nvidia-<version>` (+ `GL32` for 32-bit games).
Laptops with Intel/AMD + NVIDIA keep the desktop on the built-in GPU.

**AMD / Intel.** The kernel drivers (amdgpu, radeon, i915, xe) are already in Zig OS; missing
firmware (AMD's is not on the ISO) is fetched by `zigos-drivers`. Mesa with OpenGL and Vulkan
comes from Flathub's `org.freedesktop.Platform.GL.default` (newest branch plus the branch of
every installed runtime, 64- and 32-bit), which every game Flatpak uses.

The add-on ships: `bin/zigos-gpu`, `bin/kmod` (+ `depmod`, `modprobe` links; Zig OS has no
kmod tools) and `bin/gpgv` from Ubuntu 24.04, `share/ubuntu-archive-keyring.gpg`.

Test hooks: `ZIGOS_GPU_SYSFS` (fake `/sys/bus/pci/devices`), `ZIGOS_GPU_ROOT` (install
under another `/`), `ZIGOS_GPU_KVER`, `ZIGOS_GPU_ARCHIVE="URL SERIES"` (also
`/etc/zigos/gpu-archive`), `ZIGOS_GPU_NO_FLATPAK=1`, `ZIGOS_GPU_GPGV`, `ZIGOS_GPU_KEYRING`,
`ZIGOS_GPU_KMOD`.

## Catalog format

`catalog/games.catalog` is the whole store: the app shows exactly what is listed there,
which is how the store stays strictly about gaming. It is plain text, like a `.desktop` file.

```ini
# comment
[store]
format = 1
name = Game Store
updated = 2026-12-08

[tab emulators]              # setup | apps | emulators | capture | news, shown in file order
title = Emulators
summary = Classic consoles, PS1 and older. Bring your own BIOS files and games.

[action gpu]                 # a button that runs a Zig OS tool (Setup tab only)
tab = setup
title = Set up my GPU
summary = ...
run = /opt/zigos-games/bin/zigos-gpu setup
detect = /opt/zigos-games/bin/zigos-gpu detect
admin = yes

[flatpak org.duckstation.DuckStation]   # a Flathub app (Apps, Emulators, Capture)
tab = emulators
title = DuckStation
system = PlayStation (PS1)          # emulators: required
summary = Fast, accurate PlayStation emulator.
bring = PS1 BIOS file and your own game discs or images   # emulators: required
needs = gpu                         # optional: suggest Set up my GPU first
pairs-with = com.valvesoftware.Steam  # optional: shown as "works with"

[feed itch-new]              # a News source (News tab only)
tab = news
title = New on itch.io
kind = rss                   # rss | steam-featured
url = https://itch.io/feed/new.xml
section = coming_soon        # steam-featured only: coming_soon | new_releases | ...
```

Rules (checked by `zig test catalog/catalog.zig`, which reads `games.catalog`): known
section types and keys only, no duplicates, items only on tabs that fit them, Flathub ids
in `org.example.App` form, emulators must say which system and what the user brings,
feeds must be https. Flathub apps always install their newest version and update with
the store's Update button, like the App Store.

Not on Flathub, so substituted: **Mesen** (NES) is not on Flathub, so the NES slot uses
**puNES**; **Genesis Plus GX** exists only as a RetroArch core, so Genesis uses **BlastEm**.
RetroArch itself is left out because it can download cores for newer consoles.
