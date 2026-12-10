#!/usr/bin/env python3
"""Isolated GTK/X11 smoke tests; never use the caller's DISPLAY.

Run: dbus-run-session -- /usr/bin/python3 scripts/test_x11.py
Requires Xvfb, xdotool, xprop, xwininfo, GTK 3 + AT-SPI introspection, and ImageMagick.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().with_name("xctrl.sh")


def fixture(root):
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("GdkX11", "3.0")
    from gi.repository import Gtk, GdkX11  # noqa: F401; registers get_xid()

    def button(label, event):
        widget = Gtk.Button(label=label)
        widget.connect("clicked", lambda _: append(event))
        return widget

    def append(event):
        with (root / "events").open("a") as log:
            log.write(event + "\n")

    target = Gtk.Window(title="XCtrl test target")
    target.move(100, 90)
    target.set_default_size(320, 180)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
    for label, event in (("Save", "target"), ("Save as", "other"), ("Repeat", "repeat-1"), ("Repeat", "repeat-2")):
        box.pack_start(button(label, event), True, True, 0)
    target.add(box)
    target.show_all()
    target.present()
    cover = Gtk.Window(title="XCtrl test cover")
    cover.move(540, 90)
    cover.set_default_size(320, 180)
    cover.add(button("Cover", "cover"))
    cover.show_all()
    (root / "windows").write_text(f"{target.get_window().get_xid()} {cover.get_window().get_xid()}\n")
    Gtk.main()


def wait_value(fn):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        time.sleep(0.03)
    raise AssertionError("timed out waiting for X11 fixture")


class X11Test(unittest.TestCase):
    def setUp(self):
        for command in ("Xvfb", "xdotool", "xprop", "xwininfo", "timeout"):
            if not shutil.which(command):
                self.fail(f"missing test dependency: {command}")
        if not (shutil.which("magick") or all(shutil.which(cmd) for cmd in ("import", "identify", "convert"))):
            self.fail("missing test dependency: ImageMagick")
        tmp = tempfile.TemporaryDirectory(dir=os.getenv("PI_SCRATCH_DIR"))
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "events").touch()
        runtime = self.root / "runtime"
        runtime.mkdir(mode=0o700)
        home = self.root / "home"
        home.mkdir()
        self.env = os.environ.copy()
        for key in list(self.env):
            if key.startswith("XCTRL_") or key in ("DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "AT_SPI_BUS_ADDRESS", "GTK_MODULES", "NO_AT_BRIDGE", "GDK_BACKEND"):
                self.env.pop(key)
        self.env.update(HOME=str(home), XDG_RUNTIME_DIR=str(runtime), GDK_BACKEND="x11", XDG_SESSION_TYPE="x11",
                        GIO_USE_VFS="local",
                        XCTRL_STATE_DIR=str(runtime), XCTRL_NO_FFMPEG="1", XCTRL_FAST="1", TMPDIR=tmp.name)
        display = self.root / "display"
        with display.open("w") as stream:
            self.start(["Xvfb", "-displayfd", "1", "-screen", "0", "900x600x24", "-nolisten", "tcp", "-noreset"], stdout=stream)
        self.env["DISPLAY"] = ":" + wait_value(lambda: display.read_text().strip())
        self.start([sys.executable, __file__, "--fixture", tmp.name])
        path = self.root / "windows"
        self.target, self.cover = wait_value(lambda: path.read_text().split() if path.exists() else None)
        # With no WM, mark the two GTK windows as normal X11 clients. xdotool
        # uses WM_STATE to resolve the client beneath the pointer.
        for window in (self.target, self.cover):
            self.run_cmd(["xprop", "-id", window, "-f", "WM_STATE", "32cc", "-set", "WM_STATE", "1, 0"])
        self.xdotool("windowfocus", self.target)

    def start(self, args, **kwargs):
        process = subprocess.Popen(args, env=self.env, **kwargs)
        self.addCleanup(self.stop, process)

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(3)

    def run_cmd(self, argv, status=0):
        result = subprocess.run(argv, env=self.env, capture_output=True, text=True, timeout=25)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return result

    def cli(self, *args, status=0):
        return self.run_cmd([str(SCRIPT), *args], status=status)

    def xdotool(self, *args):
        return self.run_cmd(["xdotool", *args]).stdout.strip()

    def snapshot(self, *args):
        return self.shot_id(self.cli("shot", str(self.root / "target.png"), "--win", self.target, *args))

    def shot_id(self, result):
        match = re.search(r"^shot-id: (\S+)$", result.stdout, re.M)
        self.assertIsNotNone(match, result.stdout + result.stderr)
        return match[1]

    def events(self):
        return (self.root / "events").read_text().splitlines()

    def click(self, shot_id, x="30", y="20", status=0, extra=()):
        return json.loads(self.cli("click", "--json", "--shot-id", shot_id, x, y, *extra, status=status).stdout)

    def test_click_delivered_once(self):
        self.assertEqual(self.click(self.snapshot())["code"], "SENT")
        self.assertEqual(wait_value(self.events), ["target"])

    def test_occlusion_blocks_both_windows(self):
        shot_id = self.snapshot()
        self.xdotool("windowmove", self.cover, "100", "90", "windowraise", self.cover)
        result = self.click(shot_id, status=1)
        self.assertEqual(result["code"], "TARGET_CHANGED")
        self.assertIs(result["action_sent"], False)
        self.assertEqual(self.events(), [])

    def test_timeout_after_one_delivered_click(self):
        result = self.click(self.snapshot(), status=1, extra=("--expect-win", "^No Such Window$", "--timeout", "0.1"))
        self.assertEqual(result["code"], "EXPECT_TIMEOUT")
        self.assertIs(result["action_sent"], True)
        self.assertEqual(wait_value(self.events), ["target"])

    def test_observe_and_unique_controls(self):
        focus = self.xdotool("getwindowfocus")
        pointer = self.xdotool("getmouselocation")
        result = self.cli("observe", "--win", self.target, str(self.root / "observed.png"))
        self.shot_id(result)
        self.assertIn("screenshot: ok", result.stdout)
        self.assertIn("tree: ok", result.stdout)
        self.assertIn("'Save as'", result.stdout)
        self.assertNotIn("'Cover'", result.stdout)
        self.assertEqual(self.xdotool("getwindowfocus"), focus)
        self.assertEqual(self.xdotool("getmouselocation"), pointer)
        args = ("--win", self.target, "--unique")
        self.assertIn("2 matching controls", self.cli("ui", "click", "Save", *args, status=4).stderr)
        self.assertIn("2 matching controls", self.cli("ui", "click", "Repeat", "--exact", *args, status=4).stderr)
        self.assertEqual(self.events(), [])
        self.cli("ui", "click", "SAVE", "--exact", *args)
        self.assertEqual(wait_value(self.events), ["target"])

    def test_observe_returns_screenshot_when_window_has_no_pid(self):
        self.run_cmd(["xprop", "-id", self.target, "-remove", "_NET_WM_PID"])
        result = self.cli("observe", "--win", self.target, str(self.root / "observed.png"))
        self.shot_id(result)
        self.assertIn("screenshot: ok", result.stdout)
        self.assertIn("tree: unavailable", result.stdout)

    def test_observe_returns_tree_when_capture_fails(self):
        result = self.cli("observe", "--win", self.target, str(self.root / "events" / "unwritable.png"))
        self.assertIn("screenshot: unavailable", result.stdout)
        self.assertIn("tree: ok", result.stdout)
        self.assertIn("'Save'", result.stdout)

    @unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg not installed")
    def test_zoom_ffmpeg_only(self):
        shot_id = self.snapshot("--dual-width", "160")
        out = str(self.root / "detail-ffmpeg.png")
        bin_dir = self.root / "ffmpeg-bin"
        bin_dir.mkdir()
        for cmd in ("awk", "basename", "bash", "date", "dirname", "ffmpeg", "ffprobe", "head", "ln",
                    "mkdir", "mktemp", "mv", "rm", "timeout", "tr"):
            path = shutil.which(cmd)
            if path:
                (bin_dir / cmd).symlink_to(path)
        self.env.update(PATH=str(bin_dir), XCTRL_NO_JOURNAL="1")
        result = self.cli("zoom", out, "--shot-id", shot_id, "7x9+1+2")
        self.assertIn("image: 14x18", result.stdout)
        self.shot_id(result)

    def test_zoom_keeps_capture_time(self):
        shot_id = self.snapshot("--no-view")
        state = next(Path(self.env["XCTRL_STATE_DIR"]).glob("xctrl-state*.sh"))
        ts = str(int(time.time()) - 120)
        state.write_text(re.sub(r"^XCTRL_TS=.*$", f"XCTRL_TS={ts}", state.read_text(), flags=re.M))
        self.shot_id(self.cli("zoom", str(self.root / "timed.png"), "--shot-id", shot_id, "20x20+0+0"))
        self.assertIn(f"XCTRL_TS={ts}\n", state.read_text())

    def test_zoom_maps_preview_and_inherits_window(self):
        shot_id = self.snapshot("--dual-width", "160")  # original window: 320x180
        out = str(self.root / "zoom.png")
        self.assertIn("outside", self.cli("zoom", out, "--shot-id", shot_id, "10x10+155+0", status=1).stderr)
        result = self.cli("zoom", out, "--shot-id", shot_id, "40x19+10+2")
        self.assertIn("image: 80x38", result.stdout)
        zoom_id = self.shot_id(result)
        self.assertEqual(self.click(shot_id, status=1)["code"], "STALE_SHOT")
        self.assertEqual(self.click(zoom_id, "10", "16")["code"], "SENT")
        self.assertEqual(wait_value(self.events), ["target"])
        self.xdotool("windowmove", self.cover, "100", "90", "windowraise", self.cover)
        self.assertIs(self.click(zoom_id, "10", "16", status=1)["action_sent"], False)
        self.assertEqual(self.events(), ["target"])


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture"]:
        fixture(Path(sys.argv[2]))
    else:
        unittest.main()
