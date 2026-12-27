#!/usr/bin/env python3
"""Drive the app's window under a nested KWin and ask KWin what it sees.

Started by window-harness.sh, which gives it a private D-Bus session, home and
runtime folder. The app is judged by what the window manager reports and by
pictures, never by what the app says about itself. Pointer and key events go
through XTEST to the virtual X server, so KWin delivers them as real input.
"""

import argparse
import ctypes
import ctypes.util
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

ROOT = Path(os.environ["HF_HARNESS_ROOT"])
TITLE_BAR = 44  # HdsSize.titleBarHeight
BUTTON = 46  # width of one window button
OUTPUT = (1600, 1000)

QUERY = """
const out = [];
for (const w of workspace.windowList()) {
  if (String(w.resourceClass).indexOf('handuforge') < 0 && String(w.resourceName).indexOf('handuforge') < 0 &&
      String(w.resourceName).indexOf('handu_forge') < 0) continue;
  const g = w.frameGeometry, c = w.clientGeometry;
  out.push({id: String(w.internalId), pid: w.pid, title: String(w.caption), frame: [g.x, g.y, g.width, g.height],
    client: [c.x, c.y, c.width, c.height], minimized: w.minimized, fullscreen: w.fullScreen, output: w.output ? w.output.name : '',
    active: w.active, tiled: !!w.tile, normal: w.normalWindow});
}
callDBus('org.handuforge.Harness', '/', 'org.handuforge.Harness', 'Report',
  JSON.stringify({windows: out, screens: workspace.screens.map(s => [s.name, s.geometry.x, s.geometry.y, s.geometry.width, s.geometry.height])}));
"""

ACTIVATE = """
for (const w of workspace.windowList()) { if (String(w.internalId) === '%s') { w.minimized = false; workspace.activeWindow = w; } }
callDBus('org.handuforge.Harness', '/', 'org.handuforge.Harness', 'Report', '{}');
"""


class Failed(Exception):
    """A check that did not hold."""


def check(ok, text):
    if not ok:
        raise Failed(text)


class Reporter(dbus.service.Object):
    def __init__(self, bus):
        self.name = dbus.service.BusName("org.handuforge.Harness", bus)
        super().__init__(self.name, "/")
        self.value = None

    @dbus.service.method("org.handuforge.Harness", in_signature="s")
    def Report(self, text):
        self.value = json.loads(text)


class Pointer:
    """XTEST input on the virtual X server."""

    def __init__(self, display):
        self.x11 = ctypes.CDLL(ctypes.util.find_library("X11"))
        self.xtst = ctypes.CDLL(ctypes.util.find_library("Xtst"))
        self.x11.XOpenDisplay.restype = ctypes.c_void_p
        self.dpy = self.x11.XOpenDisplay(display.encode())
        check(self.dpy, f"no X display {display}")
        self.d = ctypes.c_void_p(self.dpy)
        self.x11.XKeysymToKeycode.argtypes = [ctypes.c_void_p, ctypes.c_ulong]

    def flush(self, wait=0.03):
        self.x11.XSync(self.d, 0)
        time.sleep(wait)

    def move(self, x, y, wait=0.03):
        self.xtst.XTestFakeMotionEvent(self.d, -1, int(x), int(y), ctypes.c_ulong(0))
        self.flush(wait)

    def button(self, down, number=1, wait=0.04):
        self.xtst.XTestFakeButtonEvent(self.d, number, 1 if down else 0, ctypes.c_ulong(0))
        self.flush(wait)

    def click(self, x, y, number=1):
        self.move(x - 2, y)
        self.move(x, y, 0.08)
        self.button(True, number)
        self.button(False, number)

    def double_click(self, x, y):
        self.click(x, y)
        time.sleep(0.05)
        self.button(True)
        self.button(False)

    def drag(self, start, end, steps=20, hold=0.15):
        self.move(start[0] - 1, start[1])
        self.move(*start, 0.1)
        self.button(True)
        # The app hands the drag to KWin once the pointer has moved a little;
        # what it moves before that is not part of KWin's drag.
        way = max(abs(end[0] - start[0]), abs(end[1] - start[1]), 1)
        for i in range(1, 5):
            self.move(start[0] + (end[0] - start[0]) * i / way, start[1] + (end[1] - start[1]) * i / way, 0.02)
        time.sleep(0.25)
        for i in range(1, steps + 1):
            t = i / steps
            self.move(start[0] + (end[0] - start[0]) * t, start[1] + (end[1] - start[1]) * t, 0.025)
        time.sleep(hold)
        self.button(False)
        time.sleep(0.25)

    def key(self, *keysyms):
        codes = [self.x11.XKeysymToKeycode(self.d, k) for k in keysyms]
        for c in codes:
            self.xtst.XTestFakeKeyEvent(self.d, c, 1, ctypes.c_ulong(0))
            self.flush()
        for c in reversed(codes):
            self.xtst.XTestFakeKeyEvent(self.d, c, 0, ctypes.c_ulong(0))
            self.flush()

    def place_outputs(self, titles_width):
        """Puts KWin's output windows side by side; nothing else places them."""
        root = self.x11.XDefaultRootWindow(self.d)
        r, p, kids, n = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.POINTER(ctypes.c_ulong)(), ctypes.c_uint()
        self.x11.XQueryTree(self.d, ctypes.c_ulong(root), ctypes.byref(r), ctypes.byref(p), ctypes.byref(kids), ctypes.byref(n))
        big = []
        for i in range(n.value):
            geo = [ctypes.c_int(), ctypes.c_int(), ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint()]
            self.x11.XGetGeometry(self.d, ctypes.c_ulong(kids[i]), ctypes.byref(r), *[ctypes.byref(g) for g in geo])
            if geo[2].value >= titles_width:
                big.append(kids[i])
        for i, w in enumerate(sorted(big)):
            self.x11.XMoveWindow(self.d, ctypes.c_ulong(w), i * titles_width, 0)
        self.flush(0.3)
        return len(big)


class Session:
    """Xvfb and one KWin, Wayland or X11."""

    def __init__(self, kind, out, scale=1.0, outputs=2):
        self.kind, self.out, self.scale = kind, out, scale
        self.outputs = outputs if kind == "wayland" else 1
        self.children = []
        self.bus = dbus.SessionBus()
        self.reporter = Reporter(self.bus)

    def spawn(self, argv, log, **env):
        e = dict(os.environ)
        for k, v in env.items():
            if v is None:
                e.pop(k, None)
            else:
                e[k] = v
        with open(self.out / log, "ab") as f:
            p = subprocess.Popen(argv, stdout=f, stderr=f, stdin=subprocess.DEVNULL, env=e)
        self.children.append(p)
        return p

    def __enter__(self):
        r, w = os.pipe()
        width = OUTPUT[0] * 2
        with open(self.out / "xvfb.log", "ab") as f:
            p = subprocess.Popen(
                ["Xvfb", "-displayfd", str(w), "-screen", "0", f"{width}x{OUTPUT[1]}x24", "-nolisten", "tcp", "-noreset"],
                pass_fds=[w], stdout=f, stderr=f, stdin=subprocess.DEVNULL)
        self.children.append(p)
        os.close(w)
        # Up to the line's end: Xvfb stops if the pipe is closed before that.
        with os.fdopen(r) as line:
            self.display = ":" + line.readline().strip()
        check(self.display != ":", "Xvfb did not start")
        check(self.display.split(".")[0] != os.environ.get("HF_CALLER_DISPLAY", "").split(".")[0], "refusing to use the caller's display")
        if self.kind == "wayland":
            self.spawn(["kwin_wayland", "--x11-display", self.display, "--socket", "hf-test", "--width", str(OUTPUT[0]), "--height",
                        str(OUTPUT[1]), "--output-count", str(self.outputs), "--no-lockscreen",
                        "--no-global-shortcuts"], "kwin.log")
        else:
            self.spawn(["kwin_x11"], "kwin.log", DISPLAY=self.display, QT_QPA_PLATFORM="xcb")
        deadline = time.time() + 30
        while not self.bus.name_has_owner("org.kde.KWin"):
            check(time.time() < deadline and self.children[-1].poll() is None, f"KWin did not start, see {self.out}/kwin.log")
            time.sleep(0.1)
        time.sleep(1.0)
        self.pointer = Pointer(self.display)
        if self.kind == "wayland":
            n = self.pointer.place_outputs(OUTPUT[0])
            check(n == self.outputs, f"{n} KWin outputs instead of {self.outputs}")
            if self.scale != 1:
                # KWin's own --scale enlarges the output instead of scaling it.
                env = dict(os.environ, WAYLAND_DISPLAY="hf-test", QT_QPA_PLATFORM="wayland")
                for screen in self.state()["screens"]:
                    subprocess.run(["kscreen-doctor", f"output.{screen[0]}.scale.{self.scale:g}"], env=env, check=True,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                width = self.state()["screens"][0][3]
                check(abs(width * self.scale - OUTPUT[0]) < 3, f"the screen is not scaled: {width} wide")
        self.pointer.move(5, OUTPUT[1] - 5)
        return self

    def __exit__(self, *_):
        for p in reversed(self.children):
            if p.poll() is None:
                p.terminate()
        for p in reversed(self.children):
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
        del self.pointer
        self.reporter.remove_from_connection()
        # The next KWin needs the name to be free.
        deadline = time.time() + 5
        while self.bus.name_has_owner("org.kde.KWin") and time.time() < deadline:
            time.sleep(0.05)

    # ---- asking KWin ---------------------------------------------------------

    def script(self, text):
        path = ROOT / "tmp" / "query.js"
        path.write_text(text)
        scripting = dbus.Interface(self.bus.get_object("org.kde.KWin", "/Scripting"), "org.kde.kwin.Scripting")
        name = "hf-harness"
        scripting.unloadScript(name)
        number = scripting.loadScript(str(path), name, signature="ss")
        self.reporter.value = None
        dbus.Interface(self.bus.get_object("org.kde.KWin", f"/Scripting/Script{number}"), "org.kde.kwin.Script").run()
        context = GLib.MainContext.default()
        deadline = time.time() + 5
        while self.reporter.value is None and time.time() < deadline:
            context.iteration(False) or time.sleep(0.003)
        scripting.unloadScript(name)
        check(self.reporter.value is not None, "KWin did not answer")
        return self.reporter.value

    def state(self):
        s = self.script(QUERY)
        kwin = dbus.Interface(self.bus.get_object("org.kde.KWin", "/KWin"), "org.kde.KWin")
        for w in s["windows"]:
            info = kwin.getWindowInfo(w["id"])
            w["no_border"] = bool(info.get("noBorder"))
            w["maximized"] = int(info.get("maximizeHorizontal", 0)) != 0 and int(info.get("maximizeVertical", 0)) != 0
            # A frame drawn by KWin makes the frame larger than the app's part.
            # `noBorder` does not tell: on Wayland it is false for a window
            # that decorates itself.
            w["decorated"] = w["frame"] != w["client"]
        return s

    def windows(self):
        return [w for w in self.state()["windows"] if w["normal"]]

    def activate(self, window):
        self.script(ACTIVATE % window["id"])

    def pixels(self):
        """The whole virtual screen, as rows of RGB bytes."""
        raw = subprocess.run(["import", "-display", self.display, "-window", "root", "-depth", "8", "rgb:-"],
                             check=True, capture_output=True).stdout
        width = OUTPUT[0] * 2 * 3
        return [raw[i:i + width] for i in range(0, len(raw), width)]

    def picture(self, name):
        path = self.out / f"{name}.png"
        subprocess.run(["import", "-display", self.display, "-window", "root", str(path)], check=True, stderr=subprocess.DEVNULL)
        return path


class App:
    """One launch of the app in a session."""

    def __init__(self, session, bundle, name, data="own", args=(), wait=True, settle=True, **env):
        self.s = session
        self.name = name
        e = {"GDK_BACKEND": session.kind, "HDS_SYSTEM_FRAME": None}
        if session.kind == "wayland":
            e.update(WAYLAND_DISPLAY="hf-test", DISPLAY=None)
        else:
            e.update(DISPLAY=session.display, WAYLAND_DISPLAY=None)
        if data == "own":
            data = ROOT / "app" / f"{session.kind}-{name}"
        if data is not None:
            e["HDS_DATA_DIR"] = str(data)
            Path(data).mkdir(parents=True, exist_ok=True)
        e.update(env)
        self.started = time.time()
        self.p = session.spawn([str(bundle / "handu_forge"), *args], f"app-{name}.log", **e)
        if wait:
            self.wait_window(settle=settle)

    def wait_window(self, limit=40, settle=True):
        deadline = time.time() + limit
        while time.time() < deadline:
            check(self.p.poll() is None, f"the app exited with {self.p.poll()} before showing a window")
            mine = self.mine()
            if mine:
                self.mapped = time.time()
                if settle:
                    self.settle()
                return mine
            time.sleep(0.02)
        raise Failed("no window within 40 s")

    def settle(self, limit=30):
        """Waits until the picture stops changing: the workbench is drawn."""
        last, same = None, 0
        deadline = time.time() + limit
        while time.time() < deadline and same < 4:
            now = self.s.pixels()
            same = same + 1 if now == last else 0
            last = now
            time.sleep(0.25)

    def mine(self):
        found = [w for w in self.s.windows() if w["pid"] == self.p.pid]
        return found[0] if found else None

    def window(self):
        w = self.mine()
        check(w is not None, "the app's window is gone")
        return w

    def until(self, test, text, limit=4):
        deadline = time.time() + limit
        while time.time() < deadline:
            w = self.window()
            if test(w):
                return w
            time.sleep(0.05)
        raise Failed(f"{text}; KWin says {json.dumps(self.window())}")

    # Positions in physical pixels of the virtual screen.
    def at(self, x, y):
        s = self.s.scale
        return (round(x * s), round(y * s))

    def button(self, which):
        f = self.window()["client"]
        from_right = {"close": 0.5, "maximize": 1.5, "minimize": 2.5}[which]
        return self.at(f[0] + f[2] - from_right * BUTTON, f[1] + TITLE_BAR / 2)

    def bar(self):
        """A part of the title bar without controls: the product's name."""
        f = self.window()["client"]
        return self.at(f[0] + 60, f[1] + TITLE_BAR / 2)

    def click(self, which):
        self.s.pointer.click(*self.button(which))

    def buttons_drawn(self):
        """How many of the three button places hold a symbol on a plain ground."""
        rows = self.s.pixels()
        drawn = 0
        for which in ("minimize", "maximize", "close"):
            x, y = self.button(which)
            half = round(8 * self.s.scale)
            cell = [rows[j][i * 3:i * 3 + 3] for j in range(y - 2 - half, y - 2 + half) for i in range(x - half, x + half)]
            ground = max(set(cell), key=cell.count)
            ink = sum(1 for c in cell if c != ground)
            drawn += 1 if 5 <= ink <= len(cell) * 0.45 else 0
        return drawn

    def exit_status(self, limit=15):
        try:
            return self.p.wait(limit)
        except subprocess.TimeoutExpired:
            raise Failed(f"the app still runs {limit} s after it was closed") from None

    def close(self):
        """Ends the app from outside, for scenarios that do not test closing."""
        if self.p.poll() is None:
            self.p.terminate()
            try:
                self.p.wait(10)
            except subprocess.TimeoutExpired:
                self.p.kill()
                self.p.wait()
        time.sleep(0.2)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()



def near(a, b, slack=2):
    return all(abs(x - y) <= slack for x, y in zip(a, b))


# ---- scenarios ---------------------------------------------------------------


def one_frame(s, bundle, name="frame"):
    """1 One title bar: KWin draws none, the app draws its three buttons."""
    with App(s, bundle, name) as a:
        w = a.window()
        s.picture("1-one-frame")
        check(not w["decorated"], f"KWin decorates the window: {w['frame']} around {w['client']}")
        check(w["title"] == "handuFORGE", f"the title is {w['title']!r}")
        check(a.buttons_drawn() == 3, f"{a.buttons_drawn()} of 3 buttons are drawn")
        a.click("maximize")
        w = a.until(lambda w: w["maximized"], "the maximize button did not maximize")
        screen = s.state()["screens"][0][1:]
        time.sleep(0.6)
        s.picture("1-maximized")
        check(near(w["frame"], screen), f"maximized is {w['frame']} on a screen of {screen}")
        check(a.buttons_drawn() == 3, "the buttons are not at the corner of the maximized window")


def system_frame(s, bundle):
    """2 System mode: KWin draws the frame, the app draws no buttons."""

    def ini(name, text):
        folder = ROOT / "app" / f"{s.kind}-{name}" / "config"
        folder.mkdir(parents=True)
        (folder / "window.ini").write_text(text)

    saved = "[window]\nversion=1\nframe=system\nwidth=1000\nheight=700\nmaximized=false\n"
    ini("sys-file", saved)
    ini("sys-overruled", saved)
    ini("sys-damaged", "[window\nversion=1\nframe=system")
    for name, env, decorated, size in (
        ("sys-env", {"HDS_SYSTEM_FRAME": "1"}, True, (1280, 800)),
        ("sys-file", {}, True, (1000, 700)),
        ("sys-overruled", {"HDS_SYSTEM_FRAME": "0"}, False, (1000, 700)),
        ("sys-damaged", {}, False, (1280, 800)),
    ):
        with App(s, bundle, name, **env) as a:
            w = a.window()
            s.picture(f"2-{name}")
            check(w["decorated"] == decorated, f"{name}: decorated is {w['decorated']}")
            check(near(w["client"][2:], size), f"{name}: the size is {w['client'][2:]}, not {size}")
            if decorated:
                a.click("minimize")
                time.sleep(0.5)
                check(not a.window()["minimized"], f"{name}: the app has a minimize button of its own")


def buttons(s, bundle):
    """3 Minimize, restore, maximize, restore; 20 closes, half of them at once."""
    with App(s, bundle, "buttons") as a:
        before = a.window()["frame"]
        a.click("minimize")
        w = a.until(lambda w: w["minimized"], "the minimize button did not minimize")
        s.activate(w)
        a.until(lambda w: not w["minimized"], "the window did not come back")
        time.sleep(0.5)
        for _ in range(2):
            a.click("maximize")
            a.until(lambda w: w["maximized"], "the maximize button did not maximize")
            time.sleep(0.5)
            a.click("maximize")
            a.until(lambda w: not w["maximized"] and near(w["frame"], before), "restore did not bring the size back")
            time.sleep(0.5)
    for i in range(20):
        early = i % 2 == 1
        a = App(s, bundle, "close", settle=False)
        if not early:
            a.settle()
        # The window is there before Flutter draws its buttons.
        deadline = time.time() + 15
        while a.buttons_drawn() != 3 and time.time() < deadline:
            time.sleep(0.01)
        a.click("close")
        status = a.exit_status()
        check(status == 0, f"close {i + 1}{' during start-up' if early else ''}: exit status {status}")


def moving(s, bundle):
    """4 Drag, the first click after it, a maximized window, an edge, the other screen."""
    with App(s, bundle, "move") as a:
        p = s.pointer
        start = a.window()["frame"]
        x, y = a.bar()
        p.drag((x, y), (x + 90, y + 60))
        a.until(lambda w: near(w["frame"][:2], (start[0] + 90 / s.scale, start[1] + 60 / s.scale), 12), "the window did not follow the drag")
        a.click("maximize")
        a.until(lambda w: w["maximized"], "the first click after a drag was lost")
        time.sleep(0.6)
        x, y = a.bar()
        p.drag((x, y), (x + 300, y + 250))
        w = a.until(lambda w: not w["maximized"], "dragging a maximized window did not restore it")
        check(near(w["frame"][2:], start[2:]), f"restored to {w['frame'][2:]}, was {start[2:]}")
        s.picture("4-dragged")
        x, y = a.bar()
        p.drag((x, y), (0, 500), hold=0.5)
        a.until(lambda w: w["frame"][0] <= 1 and w["frame"][2] != start[2], "dragging to the left edge did not tile the window")
        time.sleep(0.6)
        s.picture("4-tiled")
        x, y = a.bar()
        p.drag((x, y), (x + 200, y + 200))
        a.until(lambda w: near(w["frame"][2:], start[2:]), "dragging a tiled window did not restore its size")
        if s.outputs > 1:
            time.sleep(0.4)
            x, y = a.bar()
            # Far enough left that the buttons are on the second screen too.
            p.drag((x, y), (OUTPUT[0] + 150, y + 20), steps=40)
            a.until(lambda w: w["output"] != s.first_output, "the window did not reach the second screen")
            s.picture("4-second-screen")
            a.click("maximize")
            a.until(lambda w: w["maximized"] and w["output"] != s.first_output, "maximize on the second screen failed")


def resizing(s, bundle):
    """5 All eight edges, the smallest size, and the size at the next start."""
    data = ROOT / "app" / f"{s.kind}-size"
    with App(s, bundle, "resize", data=data) as a:
        for name, ex, ey in (("left", 0, .5), ("right", 1, .5), ("top", .4, 0), ("bottom", .5, 1),
                             ("top left", 0, 0), ("top right", 1, 0), ("bottom left", 0, 1), ("bottom right", 1, 1)):
            f = a.window()["frame"]
            spot = [f[0] + (3 if ex == 0 else f[2] - 3 if ex == 1 else f[2] * ex), f[1] + (3 if ey == 0 else f[3] - 3 if ey == 1 else f[3] * ey)]
            dx = {0: 30, 1: -30}.get(ex, 0)
            dy = {0: 24, 1: -24}.get(ey, 0)
            s.pointer.drag(a.at(*spot), a.at(spot[0] + dx, spot[1] + dy))
            want = (f[2] - abs(dx), f[3] - abs(dy))
            a.until(lambda w: near(w["frame"][2:], want, 12), f"the {name} edge did not resize to {want}")
            time.sleep(0.2)
        f = a.window()["frame"]
        s.pointer.drag(a.at(f[0] + f[2] - 3, f[1] + f[3] - 3), a.at(f[0] + 100, f[1] + 100), steps=30)
        time.sleep(0.6)
        w = a.window()
        s.picture("5-smallest")
        check(near(w["frame"][2:], (800, 560)), f"the smallest size is {w['frame'][2:]}, not 800 x 560")
        s.pointer.drag(a.at(w["frame"][0] + 797, w["frame"][1] + 557), a.at(w["frame"][0] + 977, w["frame"][1] + 677))
        time.sleep(0.4)
        size = a.window()["frame"][2:]
        a.click("close")  # before the half second in which the size is saved
        check(a.exit_status() == 0, "the exit status is not 0")
    with App(s, bundle, "resize", data=data) as a:
        w = a.window()
        check(near(w["frame"][2:], size, 1), f"the next start is {w['frame'][2:]}, not {size}")
        a.click("maximize")
        a.until(lambda w: w["maximized"], "maximize failed")
        time.sleep(1.2)
        a.click("close")
        check(a.exit_status() == 0, "the exit status is not 0")
    with App(s, bundle, "resize", data=data) as a:
        check(a.window()["maximized"], "the next start is not maximized")
        a.click("maximize")
        a.until(lambda w: not w["maximized"] and near(w["frame"][2:], size, 1), f"restore does not give {size}")


def bar_clicks(s, bundle):
    """6 Double click; a right click opens KWin's window menu at the pointer."""
    with App(s, bundle, "clicks") as a:
        s.pointer.double_click(*a.bar())
        a.until(lambda w: w["maximized"], "a double click did not maximize")
        time.sleep(0.8)
        s.pointer.double_click(*a.bar())
        a.until(lambda w: not w["maximized"], "a double click did not restore")
        time.sleep(0.8)
        x, y = a.bar()
        s.pointer.click(x, y, 3)
        time.sleep(0.8)
        s.picture("6-window-menu")
        # The menu's first entry is Maximize: choosing it proves whose menu it is.
        s.pointer.key(0xFF54)  # Down
        s.pointer.key(0xFF0D)  # Return
        a.until(lambda w: w["maximized"], "the window menu did not open")
        time.sleep(0.6)
        a.click("maximize")
        a.until(lambda w: not w["maximized"], "the first click after the window menu was lost")


def dialog_open(s, bundle):
    """7 With a dialog open the buttons and the title bar still work."""
    with App(s, bundle, "dialog") as a:
        s.pointer.key(0xFFE3, 0x6B)  # Ctrl+K, the command palette
        time.sleep(0.8)
        s.picture("7-dialog")
        check(a.buttons_drawn() == 3, "the buttons are not drawn above the dialog's barrier")
        start = a.window()["frame"]
        x, y = a.bar()
        s.pointer.drag((x, y), (x + 80, y + 50))
        a.until(lambda w: near(w["frame"][:2], (start[0] + 80 / s.scale, start[1] + 50 / s.scale), 12), "the window did not move")
        a.click("maximize")
        a.until(lambda w: w["maximized"], "maximize did not work")
        time.sleep(0.5)
        s.picture("7-dialog-maximized")
        a.click("minimize")
        a.until(lambda w: w["minimized"], "minimize did not work")
        s.activate(a.window())
        time.sleep(0.5)
        a.click("close")
        check(a.exit_status() == 0, "close did not work")


def second_launch(s, bundle):
    """8 A second start shows the first window; --new-window opens another."""
    # Without HDS_DATA_DIR: the default folders, here inside the private home.
    with App(s, bundle, "first", data=None) as a:
        a.click("minimize")
        a.until(lambda w: w["minimized"], "minimize did not work")
        b = App(s, bundle, "second", data=None, wait=False)
        check(b.exit_status() == 0, f"the second start ended with {b.p.returncode}")
        a.until(lambda w: not w["minimized"], "the second start did not bring the window back")
        time.sleep(0.5)
        check(len(s.windows()) == 1, f"{len(s.windows())} windows instead of one")
        with App(s, bundle, "new-window", data=None, args=["--new-window"]):
            check(len(s.windows()) == 2, "--new-window opened no second window")
    # Printing the versions opens no window and does not ask a running copy.
    p = App(s, bundle, "print", data=None, args=["--print-components"], wait=False)
    while p.p.poll() is None:
        check(not s.windows(), "--print-components shows a window")
        check(time.time() - p.started < 60, "--print-components does not end")
    check(p.p.returncode == 0, f"--print-components ended with {p.p.returncode}")
    with App(s, bundle, "no-bus", data=None, DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent/bus"):
        pass  # a broken session bus does not keep the app from starting


def frame_setting(s, bundle):
    """9 Settings > Appearance > Title bar: System, and back, each from the next start."""
    data = ROOT / "app" / f"{s.kind}-setting"
    ini = data / "config" / "window.ini"

    def choose(a, from_right, frame):
        """Clicks a half of the Title bar row, the second one of Settings."""
        s.pointer.key(0xFFE3, 0x2C)  # Ctrl+comma, Settings
        time.sleep(0.5)
        a.settle()
        f = a.window()["client"]
        decorated = a.window()["decorated"]
        s.pointer.click(*a.at(f[0] + f[2] - from_right, f[1] + 229))
        deadline = time.time() + 5
        while time.time() < deadline and not (ini.exists() and f"frame={frame}" in ini.read_text()):
            time.sleep(0.05)
        s.picture(f"9-choose-{frame}")
        check(ini.exists() and f"frame={frame}" in ini.read_text(), f"window.ini does not say frame={frame}")
        check(a.window()["decorated"] == decorated, "the frame changed before the next start")

    with App(s, bundle, "setting", data=data) as a:
        check(not a.window()["decorated"], "the first start is decorated")
        choose(a, 78, "system")
    with App(s, bundle, "setting", data=data) as a:
        s.picture("9-system")
        check(a.window()["decorated"], "KWin draws no frame after System was chosen")
        choose(a, 187, "app")
    with App(s, bundle, "setting", data=data) as a:
        check(not a.window()["decorated"], "KWin still draws its frame after handuFORGE was chosen")
        check(a.buttons_drawn() == 3, "the app's buttons are missing after handuFORGE was chosen")


def scaled(s, bundle):
    """11 The scaled screen: one frame, filled when maximized, buttons in place."""
    # Its own data folder: scenario 1 leaves the window maximized in the other.
    one_frame(s, bundle, "scaled")


def timing(s, bundle):
    """timing: from the launch until KWin has the window, 10 warm starts."""
    App(s, bundle, "warm").close()
    times = []
    for _ in range(10):
        a = App(s, bundle, "timed", settle=False)
        times.append(a.mapped - a.started)
        a.settle()
        a.close()
    times.sort()
    print(f"  window shown after: median {(times[4] + times[5]) / 2:.3f} s, best {times[0]:.3f} s, worst {times[-1]:.3f} s", flush=True)


SCENARIOS = {"1": one_frame, "2": system_frame, "3": buttons, "4": moving, "5": resizing, "6": bar_clicks,
             "7": dialog_open, "8": second_launch, "9": frame_setting, "11": scaled, "timing": timing}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bundle", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--session", choices=["wayland", "x11"], required=True)
    ap.add_argument("--scale", type=float, default=1.0)
    ap.add_argument("scenarios", nargs="*")
    o = ap.parse_args()
    wanted = o.scenarios or ["1", "2", "3", "4", "5", "6", "7", "8", "9"]
    unknown = [w for w in wanted if w not in SCENARIOS]
    if unknown:
        ap.error(f"unknown scenario {unknown[0]}")
    if o.scale != 1 and o.session == "x11":
        ap.error("--scale needs --session wayland")
    DBusGMainLoop(set_as_default=True)
    out = o.out / (o.session if o.scale == 1 else f"{o.session}-{o.scale:g}")
    out.mkdir(exist_ok=True)
    failed = 0
    with Session(o.session, out, o.scale) as s:
        s.first_output = s.state()["screens"][0][0]
        for name in wanted:
            title = SCENARIOS[name].__doc__.strip()
            try:
                SCENARIOS[name](s, o.bundle)
                print(f"PASS {o.session} {title}", flush=True)
            except Failed as e:
                failed += 1
                s.picture(f"{name}-failed")
                print(f"FAIL {o.session} {title}\n     {e}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main())
