#!/usr/bin/env python3
"""Tests of the generated icons: the logo's visible size, its centring, and
that the committed files are what make_icons.py makes.

The committed files are measured with the standard library alone. Only the
comparison with a fresh run needs Pillow, and is skipped without it."""

import contextlib
import importlib.util
import io
import json
import math
import shutil
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "apps" / "desktop"
BRAND = APP / "assets" / "brand"
HICOLOR = ROOT / "scripts" / "package" / "assets" / "icons"
ICO = APP / "windows" / "runner" / "resources" / "app_icon.ico"
MAC = APP / "macos" / "Runner" / "Assets.xcassets" / "AppIcon.appiconset"
IOS = APP / "ios" / "Runner" / "Assets.xcassets" / "AppIcon.appiconset"
RES = APP / "android" / "app" / "src" / "main" / "res"
BACKGROUND = (0x0C, 0x0C, 0x0E)


def paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def read_png(data: bytes) -> tuple[int, int, int, list[bytes]]:
    """Width, height, channels and rows of an 8-bit RGB or RGBA image."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG image")
    pos, packed = 8, b""
    width = height = channels = 0
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos : pos + 8])
        body = data[pos + 8 : pos + 8 + length]
        pos += length + 12
        if kind == b"IHDR":
            width, height, depth, colour, _, _, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or colour not in (2, 6) or interlace:
                raise ValueError(f"unexpected PNG format: depth {depth}, colour {colour}, interlace {interlace}")
            channels = 4 if colour == 6 else 3
        elif kind == b"IDAT":
            packed += body
    raw, stride = zlib.decompress(packed), width * channels
    rows, above = [], bytes(stride)
    for y in range(height):
        start = y * (stride + 1)
        kind, row = raw[start], bytearray(raw[start + 1 : start + 1 + stride])
        for i in range(stride):
            left = row[i - channels] if i >= channels else 0
            corner = above[i - channels] if i >= channels else 0
            add = (0, left, above[i], (left + above[i]) // 2, paeth(left, above[i], corner))[kind]
            row[i] = (row[i] + add) & 0xFF
        above = bytes(row)
        rows.append(above)
    return width, height, channels, rows


def read_ico(data: bytes) -> dict[int, bytes]:
    """The PNG image of each size in an .ico file."""
    _, kind, count = struct.unpack("<HHH", data[:6])
    if kind != 1:
        raise ValueError("not an icon file")
    images = {}
    for i in range(count):
        width, *_, length, offset = struct.unpack("<BBBBHHII", data[6 + 16 * i : 22 + 16 * i])
        images[width or 256] = data[offset : offset + length]
    return images


def tolerance(size: int) -> float:
    """Equal margins move the art by up to one pixel from its exact size, and
    the edge pixels round by up to half a pixel more."""
    return max(0.01, 1.5 / size)


def radius(data: bytes) -> float:
    """The distance from the centre to the farthest visible pixel, as a share
    of the width. The shield's corners reach farther than its sides."""
    size, _, _, rows = read_png(data)
    middle = (size - 1) / 2
    visible = ((x, y) for y, row in enumerate(rows) for x in range(size) if row[4 * x + 3] >= 128)
    return max(math.hypot(x - middle, y - middle) for x, y in visible) / size


class Icons(unittest.TestCase):
    def logo(self, data: bytes, size: int) -> tuple[float, float]:
        """Checks that the visible logo (alpha of at least half) is centred
        within a pixel, and returns its share of the width and the height."""
        width, height, channels, rows = read_png(data)
        self.assertEqual((width, height, channels), (size, size, 4))
        lines = [y for y, row in enumerate(rows) if max(row[3::4]) >= 128]
        columns = [x for x in range(size) if any(row[4 * x + 3] >= 128 for row in rows)]
        top, bottom = lines[0], size - 1 - lines[-1]
        left, right = columns[0], size - 1 - columns[-1]
        # Scaling up from 512 to 1024 doubles the master's own 1 px offset.
        slack = max(1, size // 512)
        self.assertLessEqual(abs(top - bottom), slack, f"margins {top} and {bottom}")
        self.assertLessEqual(abs(left - right), slack, f"margins {left} and {right}")
        return len(range(left, size - right)) / size, len(range(top, size - bottom)) / size

    def test_in_app_logo_has_the_same_visible_size_at_every_resolution(self):
        for size in (64, 128, 512):
            with self.subTest(size=size):
                width, height = self.logo((BRAND / f"handuforge-{size}.png").read_bytes(), size)
                self.assertTrue(0.90 <= height <= 0.93, height)
                self.assertTrue(0.79 <= width <= 0.83, width)

    def test_linux_and_windows_icons_match_the_in_app_logo(self):
        icons = {f"linux {d.name}": (d / "com.handu.handuforge.png", int(d.name.split("x")[0])) for d in HICOLOR.iterdir()}
        self.assertEqual(sorted(size for _, size in icons.values()), [16, 32, 48, 64, 128, 256, 512])
        images = {name: (path.read_bytes(), size) for name, (path, size) in icons.items()}
        ico = read_ico(ICO.read_bytes())
        self.assertEqual(sorted(ico), [16, 20, 24, 32, 40, 48, 64, 128, 256])
        images |= {f"windows {size}": (data, size) for size, data in ico.items()}
        for name, (data, size) in images.items():
            with self.subTest(icon=name):
                _, height = self.logo(data, size)
                if size == 16:
                    self.assertGreaterEqual(height, 15 / 16)  # no margin at 16 px
                else:
                    self.assertAlmostEqual(height, 0.915, delta=tolerance(size))

    def test_macos_icons_keep_the_margins_of_the_icon_grid(self):
        for size in (16, 32, 64, 128, 256, 512, 1024):
            with self.subTest(size=size):
                _, height = self.logo((MAC / f"app_icon_{size}.png").read_bytes(), size)
                self.assertAlmostEqual(height, 0.765, delta=tolerance(size))

    def test_ios_icons_are_opaque_on_the_canvas_colour(self):
        images = json.loads((IOS / "Contents.json").read_text())["images"]
        self.assertTrue(images)
        for entry in images:
            with self.subTest(icon=entry["filename"]):
                size = round(float(entry["size"].split("x")[0]) * int(entry["scale"].rstrip("x")))
                width, height, channels, rows = read_png((IOS / entry["filename"]).read_bytes())
                self.assertEqual((width, height, channels), (size, size, 3))
                for corner in (rows[0][:3], rows[0][-3:], rows[-1][:3], rows[-1][-3:]):
                    self.assertEqual(tuple(corner), BACKGROUND)

    def test_android_icons(self):
        for name, factor in (("mdpi", 1), ("hdpi", 1.5), ("xhdpi", 2), ("xxhdpi", 3), ("xxxhdpi", 4)):
            with self.subTest(density=name):
                size = round(48 * factor)
                _, height = self.logo((RES / f"mipmap-{name}" / "ic_launcher.png").read_bytes(), size)
                self.assertAlmostEqual(height, 0.915, delta=tolerance(size))
                size = round(108 * factor)
                foreground = (RES / f"mipmap-{name}" / "ic_launcher_foreground.png").read_bytes()
                _, height = self.logo(foreground, size)
                self.assertAlmostEqual(height, 0.561, delta=tolerance(size))
                # A launcher may cut the icon to a circle of 66 of its 108 dp.
                self.assertLess(radius(foreground) * 108, 33)
        colour = (RES / "values" / "ic_launcher_background.xml").read_text()
        self.assertIn('"ic_launcher_background">#%02X%02X%02X<' % BACKGROUND, colour)


@unittest.skipUnless(importlib.util.find_spec("PIL"), "Pillow is not installed")
class Script(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import make_icons

        cls.icons = make_icons

    def test_art_is_centred_on_whole_pixels_and_nearest_to_the_scale(self):
        for size in range(16, 1025):
            for scale in (self.icons.OPTICAL_SCALE, self.icons.MAC_SCALE, self.icons.ANDROID_ART_DP / 108, 1.0):
                art = self.icons.art_size(size, scale)
                self.assertEqual((size - art) % 2, 0, (size, scale))
                self.assertLessEqual(abs(art - size * scale), 1, (size, scale))
                self.assertLessEqual(art, size)

    def test_committed_icons_are_what_the_script_makes(self):
        from PIL import Image

        def pixels(path: Path) -> list[tuple[str, tuple[int, int], bytes]]:
            data = path.read_bytes()
            parts = [png for _, png in sorted(read_ico(data).items())] if path.suffix == ".ico" else [data]
            images = [Image.open(io.BytesIO(part)) for part in parts]
            return [(image.mode, image.size, image.tobytes()) for image in images]

        folders = [BRAND, HICOLOR, ICO.parent, MAC, IOS, *RES.glob("mipmap-*"), RES / "values"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for folder in folders:
                target = root / folder.relative_to(ROOT)
                target.mkdir(parents=True)
                if folder == IOS:
                    shutil.copy(folder / "Contents.json", target)
            with (
                mock.patch.object(self.icons, "ROOT", root),
                mock.patch.object(self.icons, "APP", root / APP.relative_to(ROOT)),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                self.assertEqual(self.icons.main(), 0)
            made = {path.relative_to(root) for path in root.rglob("*") if path.suffix in (".png", ".ico")}
            kept = {p.relative_to(ROOT) for folder in folders for p in folder.rglob("*") if p.suffix in (".png", ".ico")}
            self.assertEqual(made, kept)
            for path in sorted(made):
                with self.subTest(file=str(path)):
                    self.assertTrue(pixels(root / path) == pixels(ROOT / path), "run scripts/brand/make_icons.py")
            for name in ("mipmap-anydpi-v26/ic_launcher.xml", "values/ic_launcher_background.xml"):
                self.assertEqual((root / RES.relative_to(ROOT) / name).read_text(), (RES / name).read_text())


if __name__ == "__main__":
    unittest.main()
