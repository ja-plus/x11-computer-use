#!/usr/bin/env python3
"""Click regression tests. All desktop operations use fake executables."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name("xctrl.sh")

MOCK = r'''
set -eu
case "${0##*/}:$1" in
    xdotool:getdisplaygeometry) echo "${TEST_SCREEN:-800 600}" ;;
    xdotool:getwindowgeometry)
        printf 'WINDOW=42\nX=%s\nY=20\nWIDTH=200\nHEIGHT=100\nSCREEN=0\n' "${TEST_ORIGIN:-10}" ;;
    xdotool:getmouselocation)
        read -r x y < "$MOCK_DIR/pointer"
        printf 'X=%s\nY=%s\nWINDOW=%s\n' "${TEST_POINTER_X:-$x}" "$y" "${TEST_HIT:-42}" ;;
    xdotool:mousemove)
        echo move >> "$MOCK_DIR/events"
        printf '%s %s\n' "${@: -2}" > "$MOCK_DIR/pointer" ;;
    xdotool:click) echo click >> "$MOCK_DIR/events" ;;
    xdotool:search)
        echo search >> "$MOCK_DIR/events"
        if [ -f "$MOCK_DIR/result" ] && grep -qx click "$MOCK_DIR/events"; then
            if [ "${TEST_SEARCH_FAIL:-0}" = 1 ]; then echo 'X connection failed' >&2; exit 1; fi
            result=$(cat "$MOCK_DIR/result")
        else
            result=$(cat "$MOCK_DIR/before")
        fi
        [ -n "$result" ] || exit 1
        printf '%s\n' "$result" ;;
    xwininfo:-id) echo '  Parent window id: 0x2a' ;;
    import:*)
        if [[ "${@: -1}" = *xctrl_vfy_* ]]; then
            cat "$MOCK_DIR/pointer" > "${@: -1}"
        else
            echo 200x100 > "${@: -1}"
        fi ;;
    identify:*) cat "${@: -1}" ;;
    compare:*) if cmp -s "$3" "$4"; then printf '0' >&2; else printf '100' >&2; exit 1; fi ;;
    *) exit 99 ;;
esac
'''


class ClickTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=os.getenv("PI_SCRATCH_DIR"))
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        required = ("awk", "basename", "cat", "cmp", "date", "dirname", "grep", "mkdir",
                    "mktemp", "mv", "rm", "sleep", "timeout", "tr")
        for name in required:
            (bin_dir / name).symlink_to(shutil.which(name))
        for name in ("xdotool", "xwininfo", "import", "identify", "compare"):
            fake = bin_dir / name
            fake.write_text("#!/bin/bash\n" + MOCK)
            fake.chmod(0o755)
        self.env = dict(PATH=str(bin_dir), DISPLAY=":mock", MOCK_DIR=tmp.name,
                        XCTRL_NO_LOCK="1", XCTRL_NO_JOURNAL="1", XCTRL_FAST="1",
                        XCTRL_STATE_DIR=tmp.name, TMPDIR=tmp.name)
        for name, value in (("events", ""), ("pointer", "0 0\n"), ("before", "")):
            (self.root / name).write_text(value)

    def run_cli(self, *args, status=0, **env):
        result = subprocess.run(["/bin/bash", str(SCRIPT), *args], env=self.env | env,
                                capture_output=True, text=True, timeout=5)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, status, output)
        return output

    def events(self):
        return (self.root / "events").read_text().splitlines()

    def shot(self, name, *args):
        output = self.run_cli("shot", str(self.root / name), "--no-view", *args)
        return re.search(r"^shot-id: (\S+)$", output, re.M)[1]

    def test_replaced_shot_and_bounds(self):
        first = self.shot("first.png", "--crop", "200x100+0+0")
        second = self.shot("second's.png", "--crop", "200x100+20+10")
        self.assertIn("was replaced", self.run_cli("click", "--shot-id", first, "5", "5", status=1))
        self.assertIn("outside the screenshot", self.run_cli("click", "--shot-id", second, "200", "5", status=1))
        self.assertIn("(25,15)", self.run_cli("click", "--shot-id", second, "5", "5", "--dry-run"))
        self.assertIn("screen geometry changed", self.run_cli("click", "--shot-id", second, "5", "5", status=1,
                                                             TEST_SCREEN="1024 768"))
        self.assertEqual(self.events(), [])

    def test_window_move_blocks_click(self):
        shot_id = self.shot("window.png", "--win", "42")
        self.assertIn("window moved", self.run_cli("click", "--shot-id", shot_id, "5", "5", status=1,
                                                  TEST_ORIGIN="50"))
        self.assertEqual(self.events(), [])

    def test_window_obscured_and_pointer_moved(self):
        shot_id = self.shot("window.png", "--win", "42")
        # An independent window (or a broken ancestry query) must fail closed.
        (self.root / "bin/xwininfo").unlink()
        for env in ({"TEST_HIT": "99"}, {"TEST_POINTER_X": "55"}):
            self.assertIn("no click sent", self.run_cli("click", "--shot-id", shot_id, "5", "5", status=1, **env))
        self.assertEqual(self.events(), ["move", "move"])

    def test_child_window_is_accepted(self):
        shot_id = self.shot("window.png", "--win", "42")
        self.run_cli("click", "--shot-id", shot_id, "5", "5", TEST_HIT="99")
        self.assertEqual(self.events(), ["move", "click"])

    def test_hover_does_not_count_as_click_result(self):
        self.assertIn("NO pixel change", self.run_cli("click", "30", "40", "--verify"))
        self.assertEqual(self.events(), ["move", "click"])

    def test_new_window_satisfies_condition_without_screenshots(self):
        (self.root / "before").write_text("42\n")
        (self.root / "result").write_text("42\n43\n")
        self.assertIn("expected: new window 43", self.run_cli("click", "5", "5", "--expect-win", "Dialog",
                                                               "--timeout", "0"))
        self.assertEqual(self.events(), ["move", "search", "click", "search"])

    def test_existing_window_is_not_success(self):
        (self.root / "before").write_text("42\n")
        self.assertIn("click was sent", self.run_cli("click", "5", "5", "--expect-win", "Dialog",
                                                       "--timeout", "0.1", status=1))
        self.assertEqual(self.events().count("click"), 1)

    def test_window_disappears(self):
        (self.root / "before").write_text("42\n")
        (self.root / "result").write_text("")
        self.assertIn("window disappeared", self.run_cli("click", "5", "5", "--expect-win-gone", "Dialog"))

    def test_window_query_error_is_not_disappearance(self):
        (self.root / "before").write_text("42\n")
        (self.root / "result").write_text("")
        self.assertIn("click was sent", self.run_cli("click", "5", "5", "--expect-win-gone", "Dialog",
                                                       status=1, TEST_SEARCH_FAIL="1"))


if __name__ == "__main__":
    unittest.main()
