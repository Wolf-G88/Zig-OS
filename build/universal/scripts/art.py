# Wolf's universal-edition art -> zdesk raw BGRA assets.
import sys
from PIL import Image, ImageDraw, ImageOps
src, out = sys.argv[1], sys.argv[2]
def bgra(im, path):
    r, g, b, a = im.convert('RGBA').split()
    open(path, 'wb').write(Image.merge('RGBA', (b, g, r, a)).tobytes())
# wallpaper: cover-crop to 16:9, 1920x1080
wp = ImageOps.fit(Image.open(f'{src}/wallpaper.png').convert('RGBA'), (1920, 1080), Image.LANCZOS)
bgra(wp, f'{out}/wallpaper.bgra'); wp.convert('RGB').save(f'{out}/wallpaper-preview.jpg', quality=85)
# My PC: rounded-square badge
pc = Image.open(f'{src}/my-pc-icon.png').convert('RGBA').resize((256, 256), Image.LANCZOS)
mask = Image.new('L', (256, 256), 0); ImageDraw.Draw(mask).rounded_rectangle((0, 0, 255, 255), 56, fill=255)
pc.putalpha(Image.composite(pc.getchannel('A'), mask, mask))
bgra(pc.resize((64, 64), Image.LANCZOS), f'{out}/computer.bgra'); pc.save(f'{out}/computer.png')
# recycle bins: left half empty, right half full; trim to content, pad square
bins = Image.open(f'{src}/recycle-bins-empty-full.png').convert('RGBA')
w, h = bins.size
for name, box in (('trash-empty', (0, 0, w // 2, h)), ('trash-full', (w // 2, 0, w, h))):
    im = bins.crop(box)
    bb = im.getchannel('A').point(lambda v: 255 if v > 24 else 0).getbbox() or (0, 0) + im.size
    im = im.crop(bb)
    s = max(im.size); sq = Image.new('RGBA', (s, s), (0, 0, 0, 0)); sq.paste(im, ((s - im.width) // 2, (s - im.height) // 2))
    bgra(sq.resize((64, 64), Image.LANCZOS), f'{out}/{name}.bgra'); sq.resize((256, 256), Image.LANCZOS).save(f'{out}/{name}.png')
print('art ok', bins.getpixel((2, 2)), bins.getpixel((w // 2, h // 2)))
