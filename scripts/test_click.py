#!/usr/bin/env python3
"""Click regression tests. All desktop operations use fake executables."""
import json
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
    xdotool:click) echo click >> "$MOCK_DIR/events"; [ "${TEST_CLICK_FAIL:-0}" = 0 ] ;;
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
            if [[ "${@: -1}" = *xctrl_vfy_a_* && "${TEST_AFTER_FAIL:-0}" = 1 ]]; then exit 1; fi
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
        required = ("awk", "basename", "cat", "cmp", "date", "dirname", "flock", "grep", "mkdir",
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

    def invoke(self, *args, status=0, **env):
        result = subprocess.run(["/bin/bash", str(SCRIPT), *args], env=self.env | env,
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return result

    def run_cli(self, *args, **kwargs):
        result = self.invoke(*args, **kwargs)
        return result.stdout + result.stderr

    def assert_json(self, code, sent, verified, *args, status=0, verification="none", **env):
        result = self.invoke("click", "--json", *args, status=status, **env)
        self.assertEqual(json.loads(result.stdout), dict(ok=status == 0, code=code, action_sent=sent,
                             verified=verified, verification=verification, exit_code=status))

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
        for env in ({"TEST_HIT": "0"}, {"TEST_HIT": "99"}, {"TEST_POINTER_X": "55"}):
            self.assertIn("no click sent", self.run_cli("click", "--shot-id", shot_id, "5", "5", status=1, **env))
        self.assertEqual(self.events(), ["move", "move"])  # second attempt was already at the target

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

    def test_json_dry_run_and_validation(self):
        self.assert_json("DRY_RUN", False, None, "08", "9", "--dry-run")
        self.assert_json("INVALID_ARGUMENT", False, None, "invalid", "8", status=1)
        self.assert_json("STALE_SHOT", False, None, "8", "9", "--shot-id", "missing", status=1)
        self.shot("window.png", "--win", "42")
        self.assert_json("INVALID_ARGUMENT", False, None, "invalid", "8", "--view", status=1)
        self.assertEqual(self.events(), [])

    def test_json_dispatch_and_after_capture_failure(self):
        self.assert_json("SENT", True, None, "8", "9", XCTRL_NO_LOCK="0")
        self.assert_json("DISPATCH_UNKNOWN", None, None, "8", "9", status=1, TEST_CLICK_FAIL="1")
        self.assert_json("AFTER_CAPTURE_FAILED", True, None, "8", "9", "--verify", status=1,
                         verification="pixels", TEST_AFTER_FAIL="1")
        self.assert_json("NO_PIXEL_CHANGE", True, False, "8", "9", "--verify", verification="pixels")
        self.assertEqual(self.events().count("click"), 4)

    def test_json_window_timeout_and_query_failure(self):
        self.assert_json("EXPECT_TIMEOUT", True, False, "8", "9", "--expect-win", "Dialog", "--timeout", "0",
                         status=1, verification="window")
        (self.root / "events").write_text("")
        (self.root / "result").write_text("43\n")
        self.assert_json("EXPECT_QUERY_FAILED", True, None, "8", "9", "--expect-win", "Dialog", "--timeout", "0",
                         status=1, verification="window", TEST_SEARCH_FAIL="1")

    def test_json_lock_contention(self):
        import fcntl
        with (self.root / "xctrl_mock.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assert_json("LOCK_FAILED", False, None, "8", "9", status=1,
                             XCTRL_NO_LOCK="0", XCTRL_LOCK_WAIT="0")
        self.assertEqual(self.events(), [])


if __name__ == "__main__":
    unittest.main()
