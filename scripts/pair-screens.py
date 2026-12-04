"""Pairs PWA and iPhone screenshots of the same screen side by side.

usage: python3 -I pair-screens.py <pwa dir> <iphone dir> <output dir>

Both directories hold `<theme>-<screen>.png` files. Each pair is scaled to the same
height and labelled; screens present on one side only are reported.
"""
import sys
from pathlib import Path

from PIL import Image, ImageDraw

pwa_dir, ios_dir, out_dir = (Path(arg) for arg in sys.argv[1:4])
out_dir.mkdir(parents=True, exist_ok=True)
height = 1400
label = 48

pwa = {path.stem: path for path in pwa_dir.glob("*.png")}
ios = {path.stem: path for path in ios_dir.glob("*.png")}
for name in sorted(pwa.keys() | ios.keys()):
    if name not in pwa or name not in ios:
        side = "PWA" if name in pwa else "iPhone"
        print(f"{name}: {side} only")
        continue
    panels = []
    for title, path in (("PWA", pwa[name]), ("iPhone", ios[name])):
        image = Image.open(path).convert("RGB")
        image = image.resize((round(image.width * height / image.height), height))
        panel = Image.new("RGB", (image.width, height + label), "white")
        panel.paste(image, (0, label))
        ImageDraw.Draw(panel).text((12, 12), f"{title}  {name}", fill="black")
        panels.append(panel)
    gap = 24
    combined = Image.new("RGB", (sum(p.width for p in panels) + gap, height + label), (128, 128, 128))
    combined.paste(panels[0], (0, 0))
    combined.paste(panels[1], (panels[0].width + gap, 0))
    combined.save(out_dir / f"{name}.png")
