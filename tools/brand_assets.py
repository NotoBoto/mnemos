"""Generates the app's brand images from app/assets/brand (run once; the
results are committed, the build does not run this).

  python tools/brand_assets.py [--chrome PATH]

Needs Pillow and Chrome or Edge (SVG is rendered headless: no SVG package in
the app, see docs/ARCHITECTURE.md «Айдентика»). Writes:
  app/assets/brand/img/      PNG for Flutter, 1x/2.0x/3.0x, 256 colours
  app/android/.../res/       adaptive icon, monochrome layer, splash icon
  app/windows/runner/resources/app_icon.ico
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
BRAND = ROOT / "app" / "assets" / "brand"
RES = ROOT / "app" / "android" / "app" / "src" / "main" / "res"

# Flutter images: name -> (svg, logical width). Height follows the SVG.
FLUTTER = {
    "splash": ("splash", 300),
    "splash_light": ("splashLight", 300),
    "lockup": ("lockupDark", 200),
    "lockup_light": ("lockupCream", 200),
    "coin": ("full", 120),
    "coin_light": ("fullRim", 120),
}

# Android density -> scale (mdpi = 1).
DENSITIES = {"mdpi": 1, "hdpi": 1.5, "xhdpi": 2, "xxhdpi": 3, "xxxhdpi": 4}

CHROMES = [
    r"C:\Program Files\Google\Chrome\Application\chrome.exe",
    r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
    "/usr/bin/google-chrome",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
]


def svg_size(svg: Path) -> tuple[float, float]:
    import re

    head = svg.read_text(encoding="utf-8")[:400]
    box = re.search(r'viewBox="0 0 ([\d.]+) ([\d.]+)"', head)
    return float(box.group(1)), float(box.group(2))


def render(chrome: str, svg: Path, width: int, out: Path) -> None:
    """[svg] at [width] px wide, transparent, into [out]."""
    w, h = svg_size(svg)
    height = round(width * h / w)
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        shutil.copy(svg, tmp / "a.svg")
        (tmp / "a.html").write_text(
            '<html><body style="margin:0;background:transparent">'
            f'<img src="a.svg" style="width:{width}px;height:{height}px;'
            'display:block"></body></html>',
            encoding="utf-8",
        )
        shot = tmp / "a.png"
        subprocess.run(
            [
                chrome,
                "--headless=new",
                "--disable-gpu",
                "--hide-scrollbars",
                "--default-background-color=00000000",
                "--force-device-scale-factor=1",
                f"--window-size={width},{height}",
                f"--screenshot={shot}",
                (tmp / "a.html").as_uri(),
            ],
            check=True,
            capture_output=True,
        )
        save(Image.open(shot).convert("RGBA").crop((0, 0, width, height)), out)


def save(im: Image.Image, out: Path) -> None:
    """256 colours with alpha: the art is flat, the files a third of RGBA."""
    out.parent.mkdir(parents=True, exist_ok=True)
    im.quantize(colors=256, method=Image.Quantize.FASTOCTREE).save(
        out, optimize=True
    )


def resized(src: Path, size: int, out: Path) -> None:
    im = Image.open(src).convert("RGBA")
    save(im.resize((size, size), Image.Resampling.LANCZOS), out)


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--chrome")
    a = p.parse_args()
    chrome = a.chrome or next((c for c in CHROMES if os.path.exists(c)), None)
    if chrome is None:
        sys.exit("Chrome or Edge not found: pass --chrome")

    img = BRAND / "img"
    for name, (svg, width) in FLUTTER.items():
        for scale, folder in ((1, img), (2, img / "2.0x"), (3, img / "3.0x")):
            render(chrome, BRAND / "svg" / f"{svg}.svg", width * scale,
                   folder / f"{name}.png")

    # Adaptive icon: 108 dp layers; the background is a colour.
    for d, k in DENSITIES.items():
        size = round(108 * k)
        mip = RES / f"mipmap-{d}"
        resized(BRAND / "android" / "adaptiveFg-1024.png", size,
                mip / "ic_launcher_foreground.png")
        resized(BRAND / "android" / "monoLayer-1024.png", size,
                mip / "ic_launcher_monochrome.png")
        old = mip / "ic_launcher.png"  # minSdk 26: the adaptive one is used
        if old.exists():
            old.unlink()

    # System splash (Android 12+, and the launch window before it): one
    # density, scaled down by the system. Rim on the light background.
    resized(BRAND / "android" / "adaptiveFgRim-1024.png", 1024,
            RES / "drawable-xxxhdpi" / "splash_icon.png")
    resized(BRAND / "android" / "adaptiveFg-1024.png", 1024,
            RES / "drawable-night-xxxhdpi" / "splash_icon.png")

    shutil.copy(BRAND / "mnemos.ico",
                ROOT / "app" / "windows" / "runner" / "resources" /
                "app_icon.ico")


if __name__ == "__main__":
    main()
