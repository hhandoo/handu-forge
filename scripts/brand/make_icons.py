#!/usr/bin/env python3
"""Make every platform icon from the handuFORGE icon package (ADR-0057).

The source is the 512 x 512 image of the package the owner supplied, kept
unchanged in branding/handuforge/. Every icon is made from that one image:

- The shield fills the master's height, while handuLINK's logo has a margin,
  so at the same nominal size it looked larger. OPTICAL_SCALE draws it at the
  same visible size (16 px icons have no pixels to spare and stay full);
  MAC_SCALE and ANDROID_ART_DP do the same on the platforms with their own
  icon grids.
- The package's own 16, 32, 48, 180 and 192 images have no margin either.
  They are not used: mixed with the scaled sizes, the logo would jump in
  size from one icon to the next.
- The two 1024 x 1024 slots (macOS and iOS) are scaled UP from 512. They
  are only used by the App Store and Finder's largest views, neither of
  which is a supported target yet; replace them when a 1024 master exists.

Run from the repository root:  python3 scripts/brand/make_icons.py
It needs Pillow (a development tool only; nothing here ships).
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "branding" / "handuforge"
APP = ROOT / "apps" / "desktop"
APP_ID = "com.handu.handuforge"
# The canvas colour of the dark theme: the background of iOS icons
# (which must be opaque) and of the Android adaptive icon.
BACKGROUND = (0x0C, 0x0C, 0x0E, 0xFF)
# The master's share of the icon's width and height.
OPTICAL_SCALE = 0.92  # in-app, Linux, Windows, iOS and Android legacy icons
SMALL_SCALE = 1.0  # the same icons at 16 px: with a margin, the rim and the eagle blur
MAC_SCALE = 0.77  # the margins of the macOS icon grid
# The master's size on the 108 dp canvas of Android's adaptive icon, inside
# the 66 dp safe zone.
ANDROID_ART_DP = 61


def load(name: str) -> Image.Image:
    return Image.open(SRC / name).convert("RGBA")


MASTER = load("android-chrome-512x512.png")


def art_size(size: int, scale: float) -> int:
    """The whole number of pixels nearest to size * scale that leaves equal
    margins on both sides (an odd remainder would put the art off centre)."""
    return 2 * round((size * scale - size % 2) / 2) + size % 2


def icon(size: int, scale: float | None = None) -> Image.Image:
    """The logo, scaled and centred on a transparent square."""
    if scale is None:
        scale = SMALL_SCALE if size <= 16 else OPTICAL_SCALE
    art = art_size(size, scale)
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    margin = (size - art) // 2
    canvas.alpha_composite(MASTER.resize((art, art), Image.Resampling.LANCZOS), (margin, margin))
    return canvas


def save(img: Image.Image, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    img.save(path, optimize=True)
    print(f"{path.relative_to(ROOT)}  {img.size[0]}x{img.size[1]}")


def opaque(img: Image.Image) -> Image.Image:
    bg = Image.new("RGBA", img.size, BACKGROUND)
    bg.alpha_composite(img)
    return bg.convert("RGB")


def main() -> int:
    # In-app brand mark (title bar, splash, about) and the Linux window icon.
    for size in (64, 128, 512):
        save(icon(size), APP / "assets" / "brand" / f"handuforge-{size}.png")

    # Linux: hicolor theme icons named after the application id, which is
    # also the desktop entry's name and the window's Wayland app_id.
    hicolor = ROOT / "scripts" / "package" / "assets" / "icons"
    for size in (16, 32, 48, 64, 128, 256, 512):
        save(icon(size), hicolor / f"{size}x{size}" / f"{APP_ID}.png")

    # Windows: one .ico with every size Explorer and the taskbar ask for.
    ico_sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
    ico_path = APP / "windows" / "runner" / "resources" / "app_icon.ico"
    icon(256).save(ico_path, format="ICO", sizes=[(s, s) for s in ico_sizes], append_images=[icon(s) for s in ico_sizes])
    print(f"{ico_path.relative_to(ROOT)}  {ico_sizes}")

    # macOS app icon set (alpha allowed).
    mac = APP / "macos" / "Runner" / "Assets.xcassets" / "AppIcon.appiconset"
    for size in (16, 32, 64, 128, 256, 512, 1024):
        save(icon(size, MAC_SCALE), mac / f"app_icon_{size}.png")

    # iOS app icon set: opaque, as Apple requires.
    ios = APP / "ios" / "Runner" / "Assets.xcassets" / "AppIcon.appiconset"
    contents = json.loads((ios / "Contents.json").read_text())
    for entry in contents["images"]:
        points = float(entry["size"].split("x")[0])
        scale = int(entry["scale"].rstrip("x"))
        px = round(points * scale)
        save(opaque(icon(px)), ios / entry["filename"])

    # Android: legacy launcher icons and an adaptive icon (API 26+), whose
    # foreground keeps the shield inside the 66 dp safe zone of 108 dp.
    res = APP / "android" / "app" / "src" / "main" / "res"
    densities = {"mdpi": 1.0, "hdpi": 1.5, "xhdpi": 2.0, "xxhdpi": 3.0, "xxxhdpi": 4.0}
    for name, factor in densities.items():
        save(icon(round(48 * factor)), res / f"mipmap-{name}" / "ic_launcher.png")
        canvas = round(108 * factor)
        save(icon(canvas, ANDROID_ART_DP / 108), res / f"mipmap-{name}" / "ic_launcher_foreground.png")
    adaptive = res / "mipmap-anydpi-v26" / "ic_launcher.xml"
    adaptive.parent.mkdir(parents=True, exist_ok=True)
    adaptive.write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">\n'
        '    <background android:drawable="@color/ic_launcher_background" />\n'
        '    <foreground android:drawable="@mipmap/ic_launcher_foreground" />\n'
        "</adaptive-icon>\n"
    )
    colors = res / "values" / "ic_launcher_background.xml"
    colors.write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        "<resources>\n"
        '    <color name="ic_launcher_background">#%02X%02X%02X</color>\n' % BACKGROUND[:3] + "</resources>\n"
    )
    print(f"{adaptive.relative_to(ROOT)}\n{colors.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
