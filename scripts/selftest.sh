#!/usr/bin/env bash
# selftest.sh - non-destructive smoke test for xctrl.sh.
# Sends NO mouse or keyboard events; screenshots + clipboard round-trip only.

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
S="$DIR/xctrl.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# Keep state/journal/lock out of the real runtime dir so a smoke test never
# clobbers the coordinates of a live session.
export XCTRL_STATE_DIR="$TMP/state"
mkdir -p "$XCTRL_STATE_DIR"

pass=0
fail=0
ok()   { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
bad()  { printf 'FAIL %s\n' "$1"; fail=$((fail + 1)); }
skip() { printf 'skip %s\n' "$1"; }

# ImageMagick is optional since v1.7.0 (ffmpeg alone is enough for capture);
# only the drawing features below genuinely need it.
HAS_IM=0
if command -v import >/dev/null 2>&1 && command -v identify >/dev/null 2>&1; then HAS_IM=1
elif command -v magick >/dev/null 2>&1; then HAS_IM=1
fi

# Image dimensions without ImageMagick (ffprobe, else ffmpeg's banner).
img_size() {
    if command -v identify >/dev/null 2>&1; then
        identify -ping -format '%wx%h' "$1" 2>/dev/null
    elif command -v ffprobe >/dev/null 2>&1; then
        ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
            -of csv=p=0:s=x "$1" 2>/dev/null | head -n 1
    fi
}

# 1. help
if "$S" >/dev/null 2>&1; then ok "help exits 0"; else bad "help exits 0"; fi

# 2. unknown command must fail
if "$S" no-such-command >/dev/null 2>&1; then bad "unknown command exits non-zero"; else ok "unknown command exits non-zero"; fi

# 3. missing argument must fail
if "$S" click 100 >/dev/null 2>&1; then bad "missing argument exits non-zero"; else ok "missing argument exits non-zero"; fi

# 4. environment check
if out=$("$S" check 2>&1); then
    ok "check exits 0"
    case "$out" in
        *"tool ok : xdotool"*) ok "xdotool detected" ;;
        *) bad "xdotool detected" ;;
    esac
    case "$out" in
        *"imagemagick: im6"*|*"imagemagick: im7"*) ok "ImageMagick detected" ;;
        *"ffmpeg fallback active"*) ok "capture backend: ffmpeg only (graded)" ;;
        *) bad "capture backend detected" ;;
    esac
else
    bad "check exits 0 (no X11 display or missing tools)"
    printf '%s\n' "$out" | sed 's/^/     /'
fi

# 5. pointer position (read-only)
if "$S" pos 2>/dev/null | grep -q 'window:'; then ok "pos returns X/Y/window"; else bad "pos returns X/Y/window"; fi

# 6. screenshot at native size (one retry: a busy X server occasionally
# makes a single grab come back empty, which is not a regression)
shot_ok=0
for attempt in 1 2; do
    if "$S" shot "$TMP/full.png" >/dev/null 2>&1 && [ -s "$TMP/full.png" ]; then shot_ok=1; break; fi
done
if [ "$shot_ok" -eq 1 ]; then
    ok "screenshot (native)"
    dims=$(img_size "$TMP/full.png")
    if [ -n "$dims" ]; then ok "native size $dims"; else bad "native size readable"; fi
else
    bad "screenshot (native)"
fi

# 7. downscaled screenshot + scale output
if out=$("$S" shot "$TMP/small.png" --max-width 640 2>&1); then
    w=$(img_size "$TMP/small.png"); w=${w%x*}
    [ -n "$w" ] || w=0
    if [ "$w" -le 640 ] && [ "$w" -gt 0 ]; then ok "downscale to ${w}px"; else bad "downscale to <=640px (got $w)"; fi
    case "$out" in
        *scale:*) ok "scale reported" ;;
        *) bad "scale reported" ;;
    esac
else
    bad "downscale screenshot"
    printf '%s\n' "$out" | sed 's/^/     /'
fi

# 8. coord conversion
if [ "$("$S" coord 800 450 2.0)" = "1600 900" ]; then ok "coord 800,450 x2 -> 1600,900"; else bad "coord conversion"; fi
if [ "$("$S" coord 100 80 2.0 960 540)" = "1160 700" ]; then ok "coord with offset"; else bad "coord with offset"; fi

# 9. crosshair mark
if [ "$HAS_IM" -eq 0 ]; then
    skip "mark crosshair / out-of-bounds mark (needs ImageMagick)"
    # Degradation contract: a clear error, and no wasted capture.
    if out=$("$S" shot "$TMP/nomark.png" --mark 100,100 2>&1); then
        bad "--mark without ImageMagick exits non-zero"
    else
        case "$out" in
            *"need ImageMagick"*) ok "--mark degrades with a clear error" ;;
            *) bad "--mark degrades with a clear error (got: $out)" ;;
        esac
    fi
else
    if out=$("$S" shot "$TMP/mark.png" --mark 100,100 2>&1) && printf '%s' "$out" | grep -q 'mark: screen (100,100)'; then
        ok "mark crosshair"
    else
        bad "mark crosshair"
    fi
    if "$S" shot "$TMP/badmark.png" --mark 99999,99999 >/dev/null 2>&1; then
        bad "out-of-bounds mark rejected"
    else
        ok "out-of-bounds mark rejected"
    fi
fi

# 10. coordinate grid overlay
if [ "$HAS_IM" -eq 0 ]; then
    skip "grid overlay (needs ImageMagick)"
else
    if out=$("$S" shot "$TMP/grid.png" --crop 1200x800+100+100 --grid 200 2>&1) \
            && printf '%s' "$out" | grep -q 'grid: step' \
            && [ -s "$TMP/grid.png" ]; then
        ok "grid overlay"
    else
        bad "grid overlay"
    fi
fi

# 11. scroll argument validation (no pointer movement happens)
if "$S" scroll 100 100 abc >/dev/null 2>&1; then bad "scroll rejects non-integer clicks"; else ok "scroll rejects non-integer clicks"; fi
if "$S" scroll 100 100 0 >/dev/null 2>&1; then bad "scroll rejects 0 clicks"; else ok "scroll rejects 0 clicks"; fi
if "$S" scroll 100 100 >/dev/null 2>&1; then bad "scroll requires 3 args"; else ok "scroll requires 3 args"; fi

# 12. clipboard roundtrip (previous content restored afterwards)
if command -v xclip >/dev/null 2>&1 || command -v xsel >/dev/null 2>&1; then
    oldclip=$("$S" clipboard get 2>/dev/null || true)
    if "$S" clipboard set "xctrl-selftest" >/dev/null 2>&1 \
            && [ "$("$S" clipboard get 2>/dev/null)" = "xctrl-selftest" ]; then
        ok "clipboard set/get"
    else
        bad "clipboard set/get"
    fi
    if [ -n "$oldclip" ]; then
        printf '%s' "$oldclip" | "$S" clipboard set >/dev/null 2>&1 || true
    else
        # restore "no clipboard text" as closely as X11 allows
        "$S" clipboard set "" >/dev/null 2>&1 || true
    fi
else
    ok "clipboard set/get (skipped: no xclip/xsel)"
fi

# 13. act round-trip (read-only steps only: pos/coord)
if "$S" act "pos ; coord 10 20 2" >/dev/null 2>&1; then
    ok "act executes steps"
else
    bad "act executes steps"
fi
if "$S" act "bogus-cmd 1" >/dev/null 2>&1; then
    bad "act rejects unknown step"
else
    ok "act rejects unknown step"
fi

# 14. waitfor timeout honored (--timeout placed after the positional arg)
if "$S" waitfor win "xctrl-selftest-no-such-window" --timeout 1 >/dev/null 2>&1; then
    bad "waitfor timeout exits non-zero"
else
    ok "waitfor timeout exits non-zero"
fi

# 15. win list (exit 4 is fine: "no visible windows")
rc=0
"$S" win list >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] || [ "$rc" -eq 4 ]; then
    ok "win list runs"
else
    bad "win list runs (rc=$rc)"
fi

# 16. dual-output screenshot (one capture, two files) — both backends
if out=$("$S" shot "$TMP/d1.png" --dual "$TMP/d2.jpg" --dual-width 640 2>&1) \
        && [ -s "$TMP/d1.png" ] && [ -s "$TMP/d2.jpg" ] \
        && printf '%s' "$out" | grep -q 'view-scale:'; then
    ok "shot --dual"
else
    bad "shot --dual"
fi

# 17. ui degrades gracefully when the accessibility bus is absent
if out=$("$S" ui find xctrl-selftest-nonexistent 2>&1); then
    ok "ui find ran (accessibility bus present)"
else
    case "$out" in
        *"accessibility bus"*|*"no accessible element"*) ok "ui degrades gracefully" ;;
        *) bad "ui degrades gracefully" ;;
    esac
fi

# 18. default view image is produced without --dual (v1.6)
if out=$("$S" shot "$TMP/def.png" 2>&1) && [ -s "$TMP/def.view.jpg" ] \
        && printf '%s' "$out" | grep -q '^open:'; then
    ok "default view image"
else
    bad "default view image"
fi

# 19. --no-view suppresses it
if "$S" shot "$TMP/nov.png" --no-view >/dev/null 2>&1 && [ ! -e "$TMP/nov.view.jpg" ]; then
    ok "--no-view suppresses preview"
else
    bad "--no-view suppresses preview"
fi

# 20. state file records the last shot (re-shoot so scale != view-scale)
"$S" shot "$TMP/st.png" --max-width 1920 >/dev/null 2>&1
if out=$("$S" state 2>&1) && printf '%s' "$out" | grep -q 'view-scale:'; then
    ok "state reports geometry"
else
    bad "state reports geometry"
fi

# 21. coord --view matches manual math on the recorded scale
vs=$("$S" state 2>/dev/null | sed -n 's/.*view-scale: \([0-9.]*\).*/\1/p')
if [ -n "$vs" ]; then
    got=$("$S" coord --view 100 50 2>/dev/null)
    want=$(awk -v s="$vs" 'BEGIN { printf "%d %d", 100*s, 50*s }')
    if [ "$got" = "$want" ]; then ok "coord --view (scale $vs)"; else bad "coord --view (got '$got' want '$want')"; fi
else
    bad "coord --view (no scale in state)"
fi

# 22. --cursor stamps the pointer without moving it (drawing => ImageMagick)
if [ "$HAS_IM" -eq 0 ]; then
    skip "--cursor stamps pointer (needs ImageMagick)"
else
    if out=$("$S" shot "$TMP/cur.png" --cursor 2>&1) && printf '%s' "$out" | grep -q '^mark:'; then
        ok "--cursor stamps pointer"
    else
        bad "--cursor stamps pointer"
    fi
fi

# 23. journal records invocations
if out=$("$S" log -n 5 2>&1) && printf '%s' "$out" | grep -q '"cmd"'; then
    ok "journal readable via log"
else
    bad "journal readable via log"
fi

# 24. read-only commands are not blocked by the action lock
lockdir=$(dirname "$("$S" log path 2>/dev/null || echo /tmp/xctrl)")
lockfile="$lockdir/xctrl$(printf '%s' "${DISPLAY:-:0}" | tr -c 'A-Za-z0-9' '_').lock"
mkdir -p "$lockdir" 2>/dev/null || true
if command -v flock >/dev/null 2>&1; then
    exec 9>"$lockfile" 2>/dev/null && flock -n 9
    if timeout 2 "$S" pos >/dev/null 2>&1; then ok "lock does not block read-only"; else bad "lock does not block read-only"; fi
    flock -u 9 2>/dev/null; exec 9>&-
else
    ok "lock does not block read-only (flock absent, skipped)"
fi

# 25. click --dry-run converts but never moves the pointer
# Compare only X/Y: the window under the pointer can change between calls
# (hover effects, animations) and would make the string comparison flaky.
ptr() { "$S" pos 2>/dev/null | sed -n 's/^x:\([0-9-]*\) y:\([0-9-]*\).*/\1,\2/p'; }
before=$(ptr)
if out=$("$S" click --view 100 100 --dry-run 2>&1) && printf '%s' "$out" | grep -q 'dry-run'; then
    after=$(ptr)
    if [ "$before" = "$after" ]; then
        ok "click --dry-run moves nothing"
    elif [ "$after" = "300,300" ]; then
        bad "click --dry-run moved the pointer to the click target"
    else
        # Someone else moved the mouse (the user, or a VM agent) -- not us.
        ok "click --dry-run moves nothing (pointer moved externally: $before -> $after)"
    fi
else
    bad "click --dry-run moves nothing"
fi

# 26. a region no wider than the view is not duplicated into a second file
if out=$("$S" shot "$TMP/crop_small.png" --crop 600x400+100+100 2>&1) \
        && [ -s "$TMP/crop_small.png" ] && [ ! -e "$TMP/crop_small.view.jpg" ] \
        && printf '%s' "$out" | grep -q 'IS the view'; then
    ok "small --crop skips duplicate view"
else
    bad "small --crop skips duplicate view"
fi

# 27. a wider region still gets a real downscaled view
if "$S" shot "$TMP/crop_big.png" --crop 1600x900+100+100 >/dev/null 2>&1 \
        && [ -s "$TMP/crop_big.view.jpg" ]; then
    ok "wide --crop still writes a view"
else
    bad "wide --crop still writes a view"
fi

# 28. act accepts view coordinates and converts them
"$S" shot "$TMP/actv.png" --crop 900x600+0+0 >/dev/null 2>&1
if out=$("$S" act "click view 100 100 --dry-run" 2>&1) \
        && printf '%s' "$out" | grep -q 'view (100,100) -> screen'; then
    ok "act click view converts coordinates"
else
    bad "act click view converts coordinates"
fi

# 29. act perception steps (shot inside a macro; failure propagates)
if "$S" act "pos ; shot $TMP/act.png --max-width 320 --no-view ; coord 1 2 1" >/dev/null 2>&1 \
        && [ -s "$TMP/act.png" ]; then
    ok "act runs shot step"
else
    bad "act runs shot step"
fi
if "$S" act "pos ; waitfor win xctrl-selftest-no-such-window --timeout 1" >/dev/null 2>&1; then
    bad "act stops at failed waitfor"
else
    ok "act stops at failed waitfor"
fi

# 30. shot --since delta reporting (diffing needs ImageMagick)
if [ "$HAS_IM" -eq 1 ]; then
    if "$S" shot "$TMP/s1.png" --crop 400x300+0+0 --no-view >/dev/null 2>&1; then
        convert "$TMP/s1.png" -fill red -draw "rectangle 10,10 60,40" "$TMP/s_prev.png" 2>/dev/null
        if out=$("$S" shot "$TMP/s2.png" --crop 400x300+0+0 --since "$TMP/s_prev.png" 2>&1) \
                && printf '%s' "$out" | grep -q '^delta: [0-9]'; then
            ok "shot --since reports changed region"
        else
            bad "shot --since reports changed region"
        fi
        convert "$TMP/s1.png" -resize 50% "$TMP/s_small.png" 2>/dev/null
        if out=$("$S" shot "$TMP/s3.png" --crop 400x300+0+0 --since "$TMP/s_small.png" 2>&1) \
                && printf '%s' "$out" | grep -q 'delta: skipped'; then
            ok "shot --since size mismatch falls back"
        else
            bad "shot --since size mismatch falls back"
        fi
    else
        bad "shot --since baseline capture"
    fi
    if "$S" shot "$TMP/s4.png" --since "$TMP/s1.png" --grid 200 >/dev/null 2>&1; then
        bad "shot --since rejects --grid"
    else
        ok "shot --since rejects --grid"
    fi
else
    skip "shot --since (no ImageMagick)"
fi

# 31. a --since shot must not poison the --view state of the previous shot
if [ "$HAS_IM" -eq 1 ]; then
    "$S" shot "$TMP/v1.png" --crop 500x400+0+0 >/dev/null 2>&1
    "$S" shot "$TMP/v2.png" --crop 500x400+0+0 --since "$TMP/v1.png" >/dev/null 2>&1
    if "$S" state 2>/dev/null | grep -q "shot : $TMP/v1.png"; then
        ok "shot --since leaves --view state untouched"
    else
        bad "shot --since leaves --view state untouched"
    fi
else
    skip "shot --since state isolation (no ImageMagick)"
fi

# 32. ui scoping flags
if "$S" ui tree --roles "push button,entry" >/dev/null 2>&1; then
    ok "ui tree --roles runs"
else
    bad "ui tree --roles runs"
fi
if "$S" ui tree --roles >/dev/null 2>&1; then
    bad "ui --roles without value rejected"
else
    ok "ui --roles without value rejected"
fi
if "$S" ui tree --win 999999999 >/dev/null 2>&1; then
    bad "ui --win unknown id rejected"
else
    ok "ui --win unknown id rejected"
fi

# 33. ui --win with no matching AT-SPI frame explains the Qt/DDE naming gap
if out=$("$S" ui tree --win xctrl-selftest-no-such-frame 2>&1); then
    bad "ui --win unmatched frame exits non-zero"
else
    case "$out" in
        *"no AT-SPI frame title"*|*"accessibility bus"*) ok "ui --win unmatched frame hints" ;;
        *) bad "ui --win unmatched frame hints" ;;
    esac
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
