# Test only: a local Flatpak repo with stand-ins for every app in games.catalog (Flathub is
# not reachable from the build sandbox). Each stand-in records who it ran as, then waits.
#   mkgames.py REPO GPGKEY GPGHOME CATALOG BUSYBOX
import os, sys, gzip, subprocess, shutil, colorsys, re
from PIL import Image, ImageDraw, ImageFont
repo, key, gpghome, catalog, busybox = sys.argv[1:6]
work = "/tmp/mkgames"; shutil.rmtree(work, ignore_errors=True)
apps = []; cur = None
for line in open(catalog):
    m = re.match(r"\[flatpak (\S+)\]", line.strip())
    if m: cur = {"id": m.group(1)}; apps.append(cur); continue
    if line.startswith("["): cur = None; continue
    if cur is not None and "=" in line:
        k, v = line.split("=", 1); cur[k.strip()] = v.strip()
sign = [f"--gpg-sign={key}", f"--gpg-homedir={gpghome}"]
if not os.path.exists(os.path.join(repo, "config")):
    subprocess.run(["ostree", "init", "--mode=archive-z2", f"--repo={repo}"], check=True)
# runtime: busybox as /usr
rt = os.path.join(work, "runtime"); f = os.path.join(rt, "usr")
os.makedirs(os.path.join(rt, "files")); os.makedirs(os.path.join(f, "bin")); shutil.copy(busybox, os.path.join(f, "bin/busybox"))
for t in ["sh", "id", "sleep", "cat", "echo", "mkdir", "env", "date"]:
    os.symlink("busybox", os.path.join(f, "bin", t))
open(os.path.join(rt, "metadata"), "w").write("[Runtime]\nname=org.zigos.TestPlatform\nruntime=org.zigos.TestPlatform/x86_64/1\nsdk=org.zigos.TestPlatform/x86_64/1\n")
subprocess.run(["flatpak", "build-export", "--runtime", *sign, repo, rt, "1"], check=True, capture_output=True)
font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 60)
for i, a in enumerate(apps):
    aid, name = a["id"], a.get("title", a["id"])
    d = os.path.join(work, aid); f = os.path.join(d, "files")
    for sub in ["bin", "share/applications", "share/icons/hicolor/128x128/apps", "share/app-info/xmls", "share/app-info/icons/flatpak/128x128"]:
        os.makedirs(os.path.join(f, sub), exist_ok=True)
    open(os.path.join(f, "bin/launch"), "w").write(f'#!/bin/sh\nmkdir -p "$XDG_DATA_HOME"\nid > "$XDG_DATA_HOME/ran-as.txt"\necho "{name} started" >> "$XDG_DATA_HOME/ran-as.txt"\nexec sleep 100000\n')
    os.chmod(os.path.join(f, "bin/launch"), 0o755)
    im = Image.new("RGBA", (128, 128), (0, 0, 0, 0)); dr = ImageDraw.Draw(im)
    r, g, b = colorsys.hls_to_rgb((i * 0.137) % 1, 0.55, 0.55)
    dr.rounded_rectangle((6, 6, 122, 122), 28, fill=(int(r * 255), int(g * 255), int(b * 255), 255))
    w = dr.textlength(name[0], font=font); dr.text(((128 - w) / 2, 28), name[0], font=font, fill=(255, 255, 255, 255))
    ip = os.path.join(f, f"share/icons/hicolor/128x128/apps/{aid}.png"); im.save(ip)
    shutil.copy(ip, os.path.join(f, f"share/app-info/icons/flatpak/128x128/{aid}.png"))
    desk = f"[Desktop Entry]\nType=Application\nName={name}\nComment={a.get('summary','')}\nExec=launch\nIcon={aid}\nCategories=Game;\n"
    open(os.path.join(f, f"share/applications/{aid}.desktop"), "w").write(desk)
    lic = "LicenseRef-proprietary" if aid in ("com.valvesoftware.Steam", "com.discordapp.Discord") else "GPL-3.0-or-later"
    xml = f'''<?xml version="1.0" encoding="UTF-8"?>
<components version="0.8" origin="flatpak"><component type="desktop-application">
<id>{aid}</id><name>{name}</name><summary>{a.get('summary','')}</summary>
<description><p>{name} is a stand-in used to test the Zig OS Game Store. On the real store this text comes from Flathub.</p></description>
<developer id="x"><name>{name} developers</name></developer><project_license>{lic}</project_license>
<url type="homepage">https://example.org/{aid}</url><icon type="cached" height="128" width="128">{aid}.png</icon>
<categories><category>Game</category></categories><launchable type="desktop-id">{aid}.desktop</launchable>
<releases><release version="1.0"/></releases><bundle type="flatpak">app/{aid}/x86_64/stable</bundle>
{'<custom><value key="flathub::verification::verified">true</value></custom>' if i % 2 == 0 else ''}
</component></components>'''
    with gzip.open(os.path.join(f, f"share/app-info/xmls/{aid}.xml.gz"), "wt") as g: g.write(xml)
    open(os.path.join(d, "metadata"), "w").write(f"[Application]\nname={aid}\nruntime=org.zigos.TestPlatform/x86_64/1\nsdk=org.zigos.TestPlatform/x86_64/1\ncommand=launch\n\n[Context]\nshared=ipc;network;\nsockets=x11;wayland;pulseaudio;\ndevices=dri;\n")
    os.makedirs(os.path.join(d, "export/share/applications"), exist_ok=True)
    os.makedirs(os.path.join(d, "export/share/icons/hicolor/128x128/apps"), exist_ok=True)
    open(os.path.join(d, f"export/share/applications/{aid}.desktop"), "w").write(desk)
    shutil.copy(ip, os.path.join(d, f"export/share/icons/hicolor/128x128/apps/{aid}.png"))
    subprocess.run(["flatpak", "build-export", *sign, repo, d, "stable"], check=True, capture_output=True)
    print("exported", aid)
subprocess.run(["flatpak", "build-update-repo", "--generate-static-deltas", *sign, repo], check=True, capture_output=True)
