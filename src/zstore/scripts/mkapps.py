# Build stand-in Flatpak apps for a local test repo (mirrors Flathub's layout).
import os, sys, gzip, subprocess, shutil, colorsys
from PIL import Image, ImageDraw, ImageFont
APPS = [
 ("org.libreoffice.LibreOffice","LibreOffice","Office suite for documents, spreadsheets and presentations","Office;","The Document Foundation",True),
 ("org.onlyoffice.desktopeditors","ONLYOFFICE Desktop Editors","Opens and edits Word, Excel and PowerPoint files","Office;","Ascensio System SIA",True),
 ("org.mozilla.Thunderbird","Thunderbird","Email, calendar and contacts in one place","Office;Network;Email;","Mozilla",True),
 ("us.zoom.Zoom","Zoom","Video meetings, webinars and team chat","Network;VideoConference;","Zoom",True),
 ("com.github.xournalpp.xournalpp","Xournal++","Handwrite notes and sign PDF documents","Office;","Xournal++ Team",False),
 ("org.kde.okular","Okular","Read, annotate and fill in PDF files","Office;Viewer;","KDE",True),
 ("com.github.jeromerobert.pdfarranger","PDF Arranger","Merge, split, rotate and reorder PDF pages","Office;","Jerome Robert",False),
 ("com.slack.Slack","Slack","Team messaging and calls","Network;Chat;InstantMessaging;","Slack",False),
 ("com.bitwarden.desktop","Bitwarden","Keep every password safe and in sync","Utility;","Bitwarden",True),
 ("net.cozic.joplin_desktop","Joplin","Notes and to-do lists that sync across devices","Office;","Laurent Cozic",False),
 ("org.gnome.Calculator","Calculator","Arithmetic, scientific and financial calculations","Utility;","The GNOME Project",True),
 ("org.gnucash.GnuCash","GnuCash","Bookkeeping for small businesses and households","Office;Finance;","GnuCash",False),
 ("org.gimp.GIMP","GNU Image Manipulation Program","Edit photos and create images","Graphics;Photography;","The GIMP Team",True),
 ("org.videolan.VLC","VLC","Plays almost any video or music file","AudioVideo;","VideoLAN",True),
 ("org.zigos.TestNotes","Test Notes","A small test app for checking the Zig OS store","Office;","Zig OS",False),
 ("org.zigos.TestX11","X11 Test","An X11-only test app (like Zoom) for checking Xwayland","Utility;","Zig OS",False),
]
repo, key, out = sys.argv[1], sys.argv[2], sys.argv[3]
only = sys.argv[4] if len(sys.argv) > 4 else None
version = sys.argv[5] if len(sys.argv) > 5 else "1.0"
font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 60)
def icon(path, name, i):
    im = Image.new("RGBA", (128,128), (0,0,0,0)); d = ImageDraw.Draw(im)
    r,g,b = colorsys.hls_to_rgb((i*0.137)%1, 0.55, 0.55)
    d.rounded_rectangle((6,6,122,122), 28, fill=(int(r*255),int(g*255),int(b*255),255))
    t = name[0]; w = d.textlength(t, font=font)
    d.text(((128-w)/2, 28), t, font=font, fill=(255,255,255,255)); im.save(path)
for i,(aid,name,summ,cats,dev,ver) in enumerate(APPS):
    if only and aid != only: continue
    d = os.path.join(out, aid); shutil.rmtree(d, ignore_errors=True)
    f = os.path.join(d, "files")
    for sub in ["bin","share/applications","share/icons/hicolor/128x128/apps","share/app-info/xmls","share/app-info/icons/flatpak/128x128"]:
        os.makedirs(os.path.join(f,sub), exist_ok=True)
    if aid.endswith("TestX11"):
        open(os.path.join(f,"bin/launch"),"w").write(f'#!/bin/sh\nexec xterm -geometry 90x30 -T "{name}" -e sh -c \'echo "{name} {version}: running on Xwayland"; sleep 100000\'\n')
    else:
        open(os.path.join(f,"bin/launch"),"w").write(f'#!/bin/sh\nexec foot -T "{name}" sh -c \'echo "{name} {version} (store test app)"; sleep 100000\'\n')
    os.chmod(os.path.join(f,"bin/launch"),0o755)
    open(os.path.join(f,f"share/applications/{aid}.desktop"),"w").write(f"[Desktop Entry]\nType=Application\nName={name}\nComment={summ}\nExec=launch\nIcon={aid}\nCategories={cats}\n")
    icon(os.path.join(f,f"share/icons/hicolor/128x128/apps/{aid}.png"), name, i)
    shutil.copy(os.path.join(f,f"share/icons/hicolor/128x128/apps/{aid}.png"), os.path.join(f,f"share/app-info/icons/flatpak/128x128/{aid}.png"))
    catx = "".join(f"<category>{c}</category>" for c in cats.split(";") if c)
    cust = '<custom><value key="flathub::verification::verified">true</value></custom>' if ver else ""
    xml = f'''<?xml version="1.0" encoding="UTF-8"?>
<components version="0.8" origin="flatpak">
  <component type="desktop-application">
    <id>{aid}</id><name>{name}</name><summary>{summ}</summary>
    <description><p>{name} is a stand-in used to test the Zig OS store. On the real store this text comes from Flathub.</p><p>It opens a small window so the Open button can be checked.</p><ul><li>Installs from the test repository</li><li>Updates and removes like a real app</li></ul></description>
    <developer id="x"><name>{dev}</name></developer>
    <project_license>{'LicenseRef-proprietary' if aid in ('us.zoom.Zoom','com.slack.Slack') else 'GPL-3.0-or-later'}</project_license>
    <url type="homepage">https://example.org/{aid}</url>
    <icon type="cached" height="128" width="128">{aid}.png</icon>
    <categories>{catx}</categories>
    <keywords><keyword>test</keyword></keywords>
    <launchable type="desktop-id">{aid}.desktop</launchable>
    <releases><release version="{version}"/></releases>
    <bundle type="flatpak">app/{aid}/x86_64/stable</bundle>
    {cust}
  </component>
</components>'''
    with gzip.open(os.path.join(f,f"share/app-info/xmls/{aid}.xml.gz"),"wt") as g: g.write(xml)
    open(os.path.join(d,"metadata"),"w").write(f"[Application]\nname={aid}\nruntime=org.zigos.TestPlatform/x86_64/1\nsdk=org.zigos.TestPlatform/x86_64/1\ncommand=launch\n\n[Context]\nshared=ipc;network;\nsockets={"x11;" if aid.endswith("TestX11") else "wayland;fallback-x11;"}\n\n[Environment]\nLD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu\n")
    os.makedirs(os.path.join(d,"export/share/applications"), exist_ok=True)
    os.makedirs(os.path.join(d,"export/share/icons/hicolor/128x128/apps"), exist_ok=True)
    shutil.copy(os.path.join(f,f"share/applications/{aid}.desktop"), os.path.join(d,f"export/share/applications/{aid}.desktop"))
    # flatpak rewrites Exec on install; build-finish style Exec
    open(os.path.join(d,f"export/share/applications/{aid}.desktop"),"w").write(f"[Desktop Entry]\nType=Application\nName={name}\nComment={summ}\nExec=launch\nIcon={aid}\nCategories={cats}\n")
    shutil.copy(os.path.join(f,f"share/icons/hicolor/128x128/apps/{aid}.png"), os.path.join(d,f"export/share/icons/hicolor/128x128/apps/{aid}.png"))
    subprocess.run(["flatpak","build-export",f"--gpg-sign={key}","--subject",f"{name} {version}",repo,d,"stable"],check=True,capture_output=True)
    print("exported",aid,version)
