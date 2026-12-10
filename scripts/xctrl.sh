#!/usr/bin/env bash
# xctrl.sh - X11 input injection & screen capture helper (v1.7.1)
# Wraps xdotool (pointer/keyboard/window) plus one capture backend:
# ImageMagick (import/identify) or ffmpeg x11grab.
#
# Design notes (v1.6.0):
#   * `shot` also writes <out>.view.jpg (1280px) and records its geometry in
#     a state file, so vision input is cheap and `click --view` needs no math.
#   * Capture goes through ffmpeg x11grab when available (one grab, two encode
#     chains: ~0.40s vs ~1.07s for ImageMagick import + convert). `--crop` and
#     small regions stay on import because ffmpeg's ~150ms startup dominates.
#   * v1.7.0: the two backends are interchangeable. Without ImageMagick,
#     ffmpeg also handles size probing, downscaling and region diffs, so
#     shot/--verify/waitfor keep working; only drawing (--grid/--mark/
#     --cursor) still requires ImageMagick.
#   * Pointer/keyboard/clipboard commands are serialized with flock, so two
#     agents cannot fight over the cursor.
#   * Every invocation appends one JSONL line (ts/cmd/args/exit/ms) to a
#     journal; `log` reads it back. Read-only commands are never blocked.
#
# Usage: xctrl.sh <command> [args...]
#   check                          Verify X11 session and required tools
#   pos                            Print current pointer position
#   move <x> <y>                   Move pointer (no click)
#   click <x> <y> [button] [--verify] [--view|--shot-id <id>]
#                                  Move + click (button: 1=left 2=mid 3=right).
#                                  --view converts coords measured on the last
#                                  shot's view image before clicking.
#                                  --verify diffs the screen before/after the
#                                  click and warns when nothing changed nearby
#   dclick <x> <y>                 Move + double click
#   rclick <x> <y>                 Move + right click
#   drag <x1> <y1> <x2> <y2>       Press at (x1,y1), move, release at (x2,y2)
#   scroll <x> <y> <clicks>        Move + wheel scroll; positive = down, negative = up
#   act "<cmd> ; <cmd> ; ..."      Run several xctrl commands in one round-trip.
#                                  Steps: click/dclick/rclick/move/scroll/type/
#                                  key/drag/sleep/pos/coord/win/clipboard/
#                                  shot/waitfor/ui (perception steps let one
#                                  call do act -> wait -> capture).
#                                  `click view <x> <y>` inside a macro takes the
#                                  last screenshot's view coordinates.
#                                  Stops at first failure; ';' inside quoted
#                                  text is not supported.
#   type [--clipboard|--no-clipboard] [--paste-key <combo>] <text>
#                                  Paste by default; keystrokes handle Fcitx/IBus
#   key <combo>                    Send key combo, e.g. "ctrl+c" "alt+F4" "Return"
#   clipboard get|set [text]       Read/write the X CLIPBOARD selection
#                                  (set without text reads stdin)
#   waitfor win <title> [--timeout <sec>]
#                                  Block until a window matching <title> appears
#   waitfor change <x> <y> [--timeout <sec>]
#                                  Block until pixels change near (x,y)
#   ui tree                        Dump AT-SPI accessibility tree (semantic
#                                  elements with names/roles/coords)
#   ui find <text>                 Find elements whose name contains <text>
#   ui click <text>                Click the first matching element's center.
#                                  tree/find/click accept --app <substr>,
#                                  --win <id|title-substr>, --roles r1,r2 to
#                                  scope the walk (fewer DBus trips, less output)
#                                  Requires at-spi2-core (sudo apt install
#                                  at-spi2-core); degrades with a clear error
#   win search <name>              List window ids matching name (id | geometry | title)
#   win list                       List all visible windows (topmost first)
#   win activate <id|name>         Activate (focus+raise) a window by id or title
#   win geom <id|name>             Print geometry of a window id
#   shot <out> [--win <id|name>] [--crop <WxH+X+Y>] [--delay <sec>]
#              [--max-width <px>] [--quality <1-100>] [--mark <x,y>]
#              [--grid [step]] [--dual <path>] [--dual-width <px>]
#              [--cursor] [--no-view] [--since <prev.png>]
#                                  Capture screen / window / region. Writes a
#                                  1280px preview (<out>.view.jpg) unless
#                                  --no-view; --cursor stamps the pointer.
#                                  Works with ImageMagick or ffmpeg; --mark,
#                                  --grid and --cursor need ImageMagick (they
#                                  draw). See `check` for what is available.
#                                  --grid overlays a coordinate grid labeled in
#                                  screen coords (step in screen px, default
#                                  200; auto-coarsens when too dense)
#                                  --dual sets a custom preview path
#                                  --mark draws a crosshair at screen (x,y)
#                                  --since keeps only the region changed vs a
#                                  previous capture (delta: none when identical);
#                                  implies --no-view, leaves --view state alone,
#                                  needs ImageMagick; not with mark/grid/cursor
#   coord <x> <y> <scale> [off_x off_y]
#                                  Convert image coords to screen coords
#   coord --view <x> <y>           Same, using the last shot's view geometry
#   state                          Show the last shot's geometry and age
#   log [-n <count>] | log path    Recent action journal (JSONL)
#
# Env: XCTRL_FAST=1 shrinks post-action pauses (0.15-0.5s -> 0.05s) for
#      responsive apps; pair with waitfor / click --verify on slow ones.
#
# Exit codes: 0 ok, 1 usage/action error, 2 environment error, 4 not found.

set -u

cmd="${1:-}"; shift || true
export DISPLAY="${DISPLAY:-:0}"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIG_ARGS="$*"

die() { echo "ERROR: $*" >&2; exit 1; }

# Fixed JSON fields keep the core Bash-only; human diagnostics stay on stderr.
click_json=0; click_code=INVALID_ARGUMENT; action_sent=false; verified=null; verification=none
click_json_requested() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) return 0 ;;
            --shot-id|--expect-win|--expect-win-gone|--timeout) [ $# -ge 2 ] || return 1; shift ;;
        esac
        shift
    done
    return 1
}

# XCTRL_FAST=1 shrinks post-action settles for responsive apps; slow apps
# should rely on waitfor / click --verify rather than these fixed pauses.
pause() {
    if [ -n "${XCTRL_FAST:-}" ]; then sleep 0.05; else sleep "$1"; fi
}

# --- run state / journal / single-flight lock ---------------------------
# Everything runtime-scoped lives in XDG_RUNTIME_DIR (fallback /tmp) and is
# namespaced by DISPLAY so multi-seat sessions don't collide.
_disp_tag=$(printf '%s' "${DISPLAY:-:0}" | tr -c 'A-Za-z0-9' '_')
STATE_DIR="${XCTRL_STATE_DIR:-${XDG_RUNTIME_DIR:-/tmp}}"
STATE_FILE="$STATE_DIR/xctrl-state${_disp_tag}.sh"
JOURNAL="$STATE_DIR/xctrl-journal${_disp_tag}.jsonl"
LOCK_FILE="$STATE_DIR/xctrl${_disp_tag}.lock"
START_MS=$(date +%s%3N 2>/dev/null || echo 0)

json_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\t\n' '  '; }

journal_append() {
    [ "${XCTRL_NO_JOURNAL:-0}" = "1" ] && return 0
    # Steps inside an `act` macro are not logged individually: the macro itself
    # records one line, and the step list would bury everything else.
    [ "${XCTRL_IN_ACT:-0}" = "1" ] && return 0
    # Reading the journal is not an action worth journalling.
    case "$cmd" in log|state) return 0 ;; esac
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    # keep the file small: trim to the last 400 lines once it passes 500
    if [ -f "$JOURNAL" ] && [ "$(wc -l <"$JOURNAL" 2>/dev/null || echo 0)" -gt 500 ]; then
        tail -n 400 "$JOURNAL" >"$JOURNAL.tmp.$$" 2>/dev/null && mv -f "$JOURNAL.tmp.$$" "$JOURNAL"
    fi
    printf '{"ts":"%s","display":"%s","cmd":"%s","args":"%s","exit":%d,"ms":%d}\n' \
        "$(date -Is)" "$DISPLAY" "$cmd" "$(json_esc "$ORIG_ARGS")" "$1" "$2" \
        >>"$JOURNAL" 2>/dev/null || true
}

on_exit() {
    rc=$?
    dur=$(( $(date +%s%3N 2>/dev/null || echo 0) - START_MS ))
    journal_append "$rc" "$dur"
    if [ "$click_json" -eq 1 ]; then
        [ "$rc" -ne 2 ] || click_code=ENVIRONMENT_ERROR
        printf '{"ok":%s,"code":"%s","action_sent":%s,"verified":%s,"verification":"%s","exit_code":%d}\n' \
            "$([ "$rc" -eq 0 ] && echo true || echo false)" "$click_code" "$action_sent" "$verified" "$verification" "$rc" >&3
    fi
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] && [ "$rc" -ne 4 ]; then
        : # keep stderr clean; `log` has the record
    fi
    return "$rc"
}
trap on_exit EXIT

# Load the coordinates/geometry of the most recent `shot`.
state_load() {
    if [ -f "$STATE_FILE" ]; then
        # shellcheck disable=SC1090
        . "$STATE_FILE"
    fi
    XCTRL_OUT="${XCTRL_OUT:-}"; XCTRL_SCALE="${XCTRL_SCALE:-1.000}"
    XCTRL_OFF_X="${XCTRL_OFF_X:-0}"; XCTRL_OFF_Y="${XCTRL_OFF_Y:-0}"
    XCTRL_VIEW="${XCTRL_VIEW:-}"; XCTRL_VIEW_SCALE="${XCTRL_VIEW_SCALE:-}"
    [ -n "$XCTRL_VIEW_SCALE" ] || XCTRL_VIEW_SCALE="$XCTRL_SCALE"
    return 0
}

state_write() {
    local main="$1" view="$5"
    [[ "$main" = /* ]] || main="$PWD/$main"
    [[ -z "$view" || "$view" = /* ]] || view="$PWD/$view"
    mkdir -p "$STATE_DIR" 2>/dev/null || return 1
    {
        printf 'XCTRL_OUT=%q\nXCTRL_SCALE=%q\nXCTRL_OFF_X=%q\nXCTRL_OFF_Y=%q\n' "$main" "$2" "$3" "$4"
        printf 'XCTRL_VIEW=%q\nXCTRL_VIEW_SCALE=%q\nXCTRL_TS=%q\n' "$view" "$6" "${13:-$(date +%s)}"
        printf 'XCTRL_SHOT_ID=%q\nXCTRL_IMAGE_SIZE=%q\nXCTRL_SOURCE_SIZE=%q\nXCTRL_SCREEN_SIZE=%q\nXCTRL_SHOT_WINDOW=%q\nXCTRL_WINDOW_GEOM=%q\n' \
            "$7" "$8" "$9" "${10}" "${11}" "${12}"
    } >"$STATE_FILE.tmp.$$" && mv -f "$STATE_FILE.tmp.$$" "$STATE_FILE" || return 1
    return 0
}

# xdotool reports the window under the pointer; some apps expose a child
# window instead of the client. Walk ancestors only when needed, fail closed.
pointer_hits_window() {
    local wanted="$1" hit parent depth location px py
    location=$(xdotool getmouselocation --shell 2>/dev/null) || return 1
    read -r px py hit < <(awk -F= '$1=="X" {x=$2} $1=="Y" {y=$2} $1=="WINDOW" {w=$2}
        END {if (x!="" && y!="" && w!="") print x,y,w}' <<<"$location") || return 1
    [ "$px" = "$2" ] && [ "$py" = "$3" ] || return 1
    for ((depth=0; depth<32; depth++)); do
        [[ "$hit" =~ ^(0x[0-9a-fA-F]+|[0-9]+)$ ]] || return 1
        (( hit == wanted )) && return 0
        (( hit != 0 )) || return 1
        parent=$(LC_ALL=C timeout 1 xwininfo -id "$hit" -tree 2>/dev/null | awk '/Parent window id:/ {print $4; exit}')
        [ "$parent" != "$hit" ] && [ -n "$parent" ] || return 1
        hit="$parent"
    done
    return 1
}

visible_windows() {
    local result rc=0
    result=$(LC_ALL=C timeout 1 xdotool search --onlyvisible --name -- "$1" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$rc" -eq 1 ] && [ -z "$result" ] || return 1
    elif ! [[ "$result" =~ ^[0-9]+($'\n'[0-9]+)*$ ]]; then
        return 1
    fi
    printf '%s' "$result"
}

wait_click_window() {
    local mode="$1" pattern="$2" before="$3" deadline="$4" current id
    while :; do
        current=$(visible_windows "$pattern") || return 2
        if [ "$mode" = gone ]; then
            if [ -z "$current" ]; then echo "expected: matching window disappeared"; return 0; fi
        else
            while IFS= read -r id; do
                [ -n "$id" ] || continue
                if [[ $'\n'"$before"$'\n' != *$'\n'"$id"$'\n'* ]]; then
                    echo "expected: new window $id"; return 0
                fi
            done <<<"$current"
        fi
        [ "$(date +%s%3N)" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}

# --- "you are missing X, here is the command" --------------------------
# A freshly installed skill is used before anyone reads the docs, so a bare
# "xdotool not found in PATH" is not good enough: quote the exact command for
# the package manager on this box. Installing is still left to the user —
# it needs sudo, and an agent must not escalate on its own.
detect_pm() {
    for _pm in apt-get dnf pacman zypper apk; do
        if command -v "$_pm" >/dev/null 2>&1; then
            echo "$_pm"
            return
        fi
    done
    echo ""
}

# logical name -> package name (differs on Arch/openSUSE for ImageMagick)
pkg_for() {
    case "$1:$2" in
        pacman:imagemagick)   echo imagemagick ;;
        zypper:imagemagick)   echo ImageMagick ;;
        *:imagemagick)        echo imagemagick ;;
        pacman:atspi)         echo at-spi2-core ;;
        zypper:atspi)         echo at-spi2-core ;;
        *:atspi)              echo at-spi2-core ;;
        *:pygobject)          echo python3-gi ;;
        *)                    echo "$2" ;;
    esac
}

# install_hint <logical-tool>... -> "  fix: sudo apt install a b"
install_hint() {
    local pm pkgs="" t
    pm=$(detect_pm)
    if [ -z "$pm" ]; then
        printf '  fix: install %s with your package manager\n' "$*"
        return
    fi
    for t in "$@"; do
        pkgs="$pkgs $(pkg_for "$pm" "$t")"
    done
    case "$pm" in
        apt-get) echo "  fix: sudo apt install$pkgs" ;;
        dnf)     echo "  fix: sudo dnf install$pkgs" ;;
        pacman)  echo "  fix: sudo pacman -S$pkgs" ;;
        zypper)  echo "  fix: sudo zypper install$pkgs" ;;
        apk)     echo "  fix: sudo apk add$pkgs" ;;
    esac
}

need_tool() {
    command -v "$1" >/dev/null 2>&1 && return 0
    {
        echo "ERROR: '$1' not found in PATH (exit 2)"
        case "$1" in
            /usr/bin/python3) install_hint pygobject atspi ;;
            *)                install_hint "$1" ;;
        esac
        echo "  then: $SELF check"
    } >&2
    exit 2
}

# ImageMagick 6 ships import/identify/convert; ImageMagick 7 ships `magick`.
IM_MODE=""
if command -v import >/dev/null 2>&1 && command -v identify >/dev/null 2>&1; then
    IM_MODE="im6"
elif command -v magick >/dev/null 2>&1; then
    IM_MODE="im7"
fi

im_import() {
    if [ "$IM_MODE" = "im6" ]; then import "$@"; else magick import "$@"; fi
}

im_identify() {
    if [ "$IM_MODE" = "im6" ]; then identify "$@"; else magick identify "$@"; fi
}

im_convert() {
    if [ "$IM_MODE" = "im6" ]; then convert "$@"; else magick "$@"; fi
}

im_compare() {
    if [ "$IM_MODE" = "im6" ]; then compare "$@"; else magick compare "$@"; fi
}

warn_wayland() {
    if [ "${XDG_SESSION_TYPE:-}" = "wayland" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        echo "WARN: Wayland session; xdotool/import only cover XWayland (X11) windows; native Wayland content may be missing." >&2
    fi
}

require_x11() {
    need_tool xdotool
    if ! xdotool getdisplaygeometry >/dev/null 2>&1; then
        echo "ERROR: cannot talk to X display '${DISPLAY}' (X11 session? correct DISPLAY?)" >&2
        exit 2
    fi
}

# Warp the pointer to (x,y), waiting until it arrives.
# xdotool mousemove --sync polls ~15s when the pointer is ALREADY at the
# target (no motion event is generated to wait for), so short-circuit that
# case by checking the current position first.
warp() {
    eval "$(xdotool getmouselocation --shell 2>/dev/null)" || true
    if [ "${X:-}" = "$1" ] && [ "${Y:-}" = "$2" ]; then
        return 0
    fi
    xdotool mousemove --sync "$1" "$2"
}

screen_geometry() {
    xdotool getdisplaygeometry 2>/dev/null | awk 'NF>=2 {print $1"x"$2}'
}

resolve_win_id() {
    # Numeric id passes through. By title, pick the LARGEST match: Electron,
    # Qt and GTK apps commonly expose hidden 10x10 helper windows carrying the
    # same title, and `head -n 1` tends to return exactly those.
    case "$1" in
        ''|*[!0-9]*)
            best=""; bestarea=0
            for id in $(xdotool search --name "$1" 2>/dev/null); do
                wgeo=$(xdotool getwindowgeometry --shell "$id" 2>/dev/null) || continue
                gw=$(printf '%s\n' "$wgeo" | awk -F= '/^WIDTH=/{print $2}')
                gh=$(printf '%s\n' "$wgeo" | awk -F= '/^HEIGHT=/{print $2}')
                is_uint "${gw:-}" && is_uint "${gh:-}" || continue
                area=$(( gw * gh ))
                if [ "$area" -gt "$bestarea" ]; then best="$id"; bestarea=$area; fi
            done
            [ -n "$best" ] && echo "$best"
            ;;
        *) echo "$1" ;;
    esac
}

# --- ImageMagick-free fallbacks ----------------------------------------
# Everything that pixels need (read size, downscale, region diff) has an
# ffmpeg equivalent, so a box without ImageMagick still gets shot/verify/
# waitfor. Only the annotation features (--grid/--mark/--cursor) genuinely
# need ImageMagick, since they draw.
HAS_FFMPEG=0
command -v ffmpeg >/dev/null 2>&1 && HAS_FFMPEG=1

# ffmpeg present at all? Callers that also honour XCTRL_NO_FFMPEG (the
# performance opt-out) check it separately — that switch is about speed, and
# without ImageMagick there is nothing to fall back to.
ff_usable() { [ "$HAS_FFMPEG" -eq 1 ]; }

ff_img_size() {
    # $1: image path -> "WxH" (empty when unreadable)
    if command -v ffprobe >/dev/null 2>&1; then
        ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
            -of csv=p=0:s=x "$1" 2>/dev/null | head -n 1
    else
        # ffprobe can be packaged separately; parse the banner instead
        ffmpeg -hide_banner -nostdin -i "$1" 2>&1 \
            | awk 'match($0, /[0-9]+x[0-9]+/) { print substr($0, RSTART, RLENGTH); exit }'
    fi
}

img_size() {
    # $1: image path -> "WxH" (empty when unreadable)
    if [ -n "$IM_MODE" ]; then
        # -ping only parses the header: 8ms vs ~90ms for a full 4K PNG decode.
        im_identify -ping -format '%wx%h' "$1" 2>/dev/null
        return
    fi
    ff_img_size "$1"
}

# Downscale keeping aspect ratio: `scale='min(max,iw)':-2` is the ffmpeg
# spelling of ImageMagick's `-resize Wx>` (never upscale, even height).
# `-f image2` is mandatory: callers write to `<name>.tmp.<pid>`, which has no
# extension for ffmpeg to infer the container from (ImageMagick never cared).
ff_resize() {
    local fin="$1" fout="$2" fmax="$3" fj="$4" fq="$5" fqs
    is_uint "$fmax" && [ "$fmax" -gt 0 ] || return 1
    if [ "$fj" -eq 1 ]; then
        fqs=$(( 31 - fq * 30 / 100 ))
        [ "$fqs" -lt 2 ] && fqs=2
        [ "$fqs" -gt 31 ] && fqs=31
        timeout 20 ffmpeg -loglevel error -nostdin -y -i "$fin" \
            -vf "scale='min(${fmax},iw)':-2:flags=lanczos" -frames:v 1 \
            -c:v mjpeg -q:v "$fqs" -f image2 "$fout" 2>/dev/null
    else
        timeout 20 ffmpeg -loglevel error -nostdin -y -i "$fin" \
            -vf "scale='min(${fmax},iw)':-2:flags=lanczos" -frames:v 1 \
            -c:v png -f image2 "$fout" 2>/dev/null
    fi
}

# Region differs? Used by --verify and `waitfor change` when ImageMagick's
# `compare -metric AE` is unavailable. Byte comparison gives the same
# changed/unchanged answer, just without the pixel count.
ff_differs() {
    local a="$1" b="$2"
    if command -v cmp >/dev/null 2>&1; then
        ! cmp -s "$a" "$b"
    else
        [ "$(ff_img_size "$a")" = "$(ff_img_size "$b")" ] || return 0
        [ "$(cksum <"$a")" != "$(cksum <"$b")" ]
    fi
}

# Grab one screen rectangle into $1 — the capture half of --verify and
# `waitfor change`. Same rectangle either way, so the diff stays honest.
grab_region() {
    local gout="$1" gw="$2" gh="$3" gx="$4" gy="$5"
    if [ -n "$IM_MODE" ]; then
        im_import -window root -crop "${gw}x${gh}+${gx}+${gy}" "$gout"
    else
        timeout 20 ffmpeg -loglevel error -nostdin -y -f x11grab \
            -video_size "${gw}x${gh}" -draw_mouse 0 -i "${DISPLAY}+${gx},${gy}" \
            -frames:v 1 "$gout" 2>/dev/null
    fi
}

# Fast path: one x11grab frame feeding two encode chains (native + view
# preview). Fullscreen or a rectangle; for small regions `import` is faster
# because ffmpeg has a fixed ~150ms startup cost, so `--crop` keeps using it.
# `-draw_mouse 0` keeps the output identical to `import` (no pointer drawn).
# Optional args 6-9 select a rectangle: <x> <y> <w> <h> (window capture).
# Optional arg 10 caps the main image width (--max-width), so the downscale
# happens inside the same grab instead of a second ImageMagick pass.
ffmpeg_capture() {
    local fout="$1" fjpeg="$2" fview="$3" fvw="$4" fq="$5"
    local cx="${6:-}" cy="${7:-}" cw="${8:-}" ch="${9:-}" fmax="${10:-0}"
    local fgeo fw fh fqs fmain fvc fin fmap fmfilter
    if [ -n "$cw" ] && [ -n "$ch" ]; then
        fw="$cw"; fh="$ch"; fin="${DISPLAY}+${cx},${cy}"
    else
        fgeo=$(screen_geometry)
        fw=${fgeo%x*}; fh=${fgeo#*x}
        fin="${DISPLAY}"
    fi
    [ -n "$fw" ] && [ -n "$fh" ] || return 1
    # map ImageMagick 1-100 quality onto ffmpeg's 31..2 qscale
    fqs=$(( 31 - fq * 30 / 100 ))
    [ "$fqs" -lt 2 ] && fqs=2
    [ "$fqs" -gt 31 ] && fqs=31
    if [ "$fjpeg" -eq 1 ]; then
        fmain=(-c:v mjpeg -q:v "$fqs")
    else
        fmain=(-c:v png -compression_level 3)
    fi
    # Main-image cap: when --max-width is set, scale inside the grab instead of
    # running a second ImageMagick convert afterwards (that pass costs ~0.7s of
    # CPU on a 4K frame here, more than the capture itself).
    fmap="[m]"
    fmfilter=""
    if is_uint "${fmax:-}" && [ "${fmax:-0}" -gt 0 ] 2>/dev/null; then
        fmfilter=";[m]scale='min(${fmax},iw)':-2:flags=bilinear[ms]"
        fmap="[ms]"
    fi
    if [ -n "$fview" ]; then
        case "$fview" in
            *.png|*.PNG) fvc=(-c:v png -compression_level 3) ;;
            *)           fvc=(-c:v mjpeg -q:v "$fqs") ;;
        esac
        # Every output needs its own -frames:v 1 + -update 1: the image2 muxer
        # otherwise keeps grabbing frames and the command never returns.
        # `min()` so a window smaller than the preview width is never upscaled
        # (upscaling adds tokens, not detail). Matches ff_resize.
        timeout 20 ffmpeg -loglevel error -nostdin -f x11grab -video_size "${fw}x${fh}" \
            -draw_mouse 0 -i "$fin" \
            -filter_complex "[0:v]split=2[m][v];[v]scale='min(${fvw},iw)':-2:flags=bilinear[vs]${fmfilter}" \
            -map "$fmap" -frames:v 1 "${fmain[@]}" -update 1 -y "$fout" \
            -map "[vs]" -frames:v 1 "${fvc[@]}" -update 1 -y "$fview" 2>/dev/null || return 1
        [ -s "$fview" ] || return 1
    elif [ -n "$fmfilter" ]; then
        timeout 20 ffmpeg -loglevel error -nostdin -f x11grab -video_size "${fw}x${fh}" \
            -draw_mouse 0 -i "$fin" -frames:v 1 \
            -vf "scale='min(${fmax},iw)':-2:flags=bilinear" \
            "${fmain[@]}" -update 1 -y "$fout" 2>/dev/null || return 1
    else
        timeout 20 ffmpeg -loglevel error -nostdin -f x11grab -video_size "${fw}x${fh}" \
            -draw_mouse 0 -i "$fin" -frames:v 1 \
            "${fmain[@]}" -update 1 -y "$fout" 2>/dev/null || return 1
    fi
    [ -s "$fout" ] || return 1
    return 0
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# Match the current single XKB layout and variant, never assume US. If more
# than one engine matches (or XKB has multiple groups), require an override.
ibus_direct_engine() {
    local chosen="${XCTRL_IBUS_DIRECT_ENGINE:-}" engines xkb key value layout="" variant=""
    engines=$(LC_ALL=C timeout 1 ibus list-engine 2>/dev/null) || return 1
    if [ -n "$chosen" ]; then
        case "$chosen" in xkb:*) ;; *) return 1 ;; esac
        awk -v engine="$chosen" '$1 == engine {print $1; found=1; exit} END {if (!found) exit 1}' <<<"$engines"
        return $?
    fi

    xkb=$(LC_ALL=C timeout 1 setxkbmap -query 2>/dev/null) || return 1
    while read -r key value; do
        case "$key" in
            layout:) layout="$value" ;;
            variant:) variant="$value" ;;
        esac
    done <<<"$xkb"
    [[ "$layout" =~ ^[a-zA-Z0-9_-]+$ && "$variant" =~ ^[a-zA-Z0-9_-]*$ ]] || return 1
    awk -v prefix="xkb:$layout:$variant:" 'index($1,prefix)==1 && !seen[$1]++ { engine=$1; count++ }
        END {if (count==1) print engine; else exit 1}' <<<"$engines"
}

# Only the keystroke path touches the IME. Scope cleanup traps to this subshell
# so the outer action journal and locking behavior stay unchanged.
type_keystrokes() (
    local remote="" candidate state sent=0 restore_state direct_engine
    local candidates=(fcitx5-remote fcitx-remote ibus)
    if [ "${XMODIFIERS:-}" = '@im=ibus' ]; then
        candidates=(ibus fcitx5-remote fcitx-remote)
    fi

    ime_state() {
        if [ "$1" = ibus ]; then LC_ALL=C timeout 1 ibus engine 2>/dev/null
        else timeout 1 "$1" 2>/dev/null; fi
    }
    set_ime_state() {
        if [ "$remote" = ibus ]; then
            timeout 1 ibus engine "$1" >/dev/null 2>&1
        elif [ "$1" = 2 ]; then
            timeout 1 "$remote" -o >/dev/null 2>&1
        else
            timeout 1 "$remote" -c >/dev/null 2>&1
        fi
    }
    wait_ime_state() {
        local wanted="$1" observed attempt
        for attempt in 1 2 3 4 5; do
            observed=$(ime_state "$remote") || return 1
            [ "$observed" = "$wanted" ] && return 0
            sleep 0.05
        done
        return 1
    }

    restore_ime() {
        local rc=$?
        trap - EXIT
        # Give the application time to process the last queued X11 key events.
        if [ "$sent" = 1 ]; then sleep 0.15; fi
        if [ "$(ime_state "$remote")" != "$restore_state" ]; then
            if ! set_ime_state "$restore_state" || ! wait_ime_state "$restore_state"; then
                echo "WARN: could not restore $remote to '$restore_state'; check your input method state." >&2
            fi
        fi
        exit "$rc"
    }

    for candidate in "${candidates[@]}"; do
        command -v "$candidate" >/dev/null 2>&1 || continue
        state=$(ime_state "$candidate") || continue
        if [ "$candidate" = ibus ]; then
            [[ "$state" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.:+-]*$ ]] || continue
        else
            case "$state" in 1|2) ;; *) continue ;; esac
        fi
        remote="$candidate"
        break
    done

    direct_engine=""
    if [ -z "$remote" ]; then
        echo "WARN: no usable Fcitx/Fcitx5 or IBus state detected; keystrokes may be intercepted by the input method." >&2
    elif [ "$remote" = ibus ]; then
        case "$state" in
            xkb:*) ;;  # Already a keyboard engine.
            *) direct_engine=$(ibus_direct_engine) || die "no unambiguous IBus direct engine; set XCTRL_IBUS_DIRECT_ENGINE to an xkb: engine from 'ibus list-engine', or use clipboard paste" ;;
        esac
    elif [ "$state" = 2 ]; then
        direct_engine=1
    fi

    if [ -n "$direct_engine" ]; then
        restore_state="$state"
        trap restore_ime EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        if ! set_ime_state "$direct_engine" || ! wait_ime_state "$direct_engine"; then
            die "cannot confirm $remote switched to direct input; no keystrokes sent (switch manually or use clipboard paste)"
        fi
    fi

    sent=1
    xdotool type --delay 30 -- "$1" || die "typing failed (focused window? non-ASCII text is not always supported)"
)

# Paste text through the X clipboard, then restore the previous clipboard.
# Pasting avoids IME candidate composition and supports Unicode text.
paste_text() {
    ptext="$1"
    pastekey="${2:-ctrl+v}"

    clipper=""
    if command -v xclip >/dev/null 2>&1; then
        clipper="xclip"
    elif command -v xsel >/dev/null 2>&1; then
        clipper="xsel"
    fi
    if [ -z "$clipper" ]; then
        echo "WARN: xclip/xsel not found; falling back to keystrokes. Non-ASCII text may be dropped. Install xclip or xsel to enable pasting." >&2
        type_keystrokes "$ptext"
        return $?
    fi

    oldfile=$(mktemp)
    had=0
    if [ "$clipper" = "xclip" ]; then
        timeout 1 xclip -selection clipboard -o >"$oldfile" 2>/dev/null && had=1
        printf '%s' "$ptext" | xclip -selection clipboard >/dev/null 2>&1 || { rm -f "$oldfile"; die "cannot write clipboard"; }
    else
        timeout 1 xsel --clipboard --output >"$oldfile" 2>/dev/null && had=1
        printf '%s' "$ptext" | xsel --clipboard --input >/dev/null 2>&1 || { rm -f "$oldfile"; die "cannot write clipboard"; }
    fi

    pause 0.15
    if ! xdotool key --clearmodifiers -- "$pastekey"; then
        rm -f "$oldfile"
        die "paste key '$pastekey' failed (try --paste-key ctrl+shift+v for terminals)"
    fi
    pause 0.3

    if [ "$had" -eq 1 ]; then
        if [ "$clipper" = "xclip" ]; then
            xclip -selection clipboard <"$oldfile" >/dev/null 2>&1 || true
        else
            xsel --clipboard --input <"$oldfile" >/dev/null 2>&1 || true
        fi
    else
        if [ "$clipper" = "xclip" ]; then
            printf '' | xclip -selection clipboard >/dev/null 2>&1 || true
        else
            printf '' | xsel --clipboard --input >/dev/null 2>&1 || true
        fi
    fi
    rm -f "$oldfile"
    echo "typed via clipboard ($clipper, paste key '$pastekey'); clipboard restored: $([ "$had" -eq 1 ] && echo yes || echo cleared)" >&2
}

usage() {
    cat <<'EOF'
Usage: xctrl.sh <command> [args...]
  check                          Verify X11 session and required tools
  pos                            Print current pointer position
  move <x> <y>                   Move pointer (no click)
  click <x> <y> [button] [--view|--shot-id <id>] [--dry-run]
               [--verify | --expect-win <regex> | --expect-win-gone <regex>]
               [--timeout <seconds>] [--json]
                                 --shot-id binds image coordinates to a screenshot
                                 --verify checks for a local pixel change
                                 --json separates dispatch from verification
  dclick <x> <y>                 Move + double click
  rclick <x> <y>                 Move + right click
  drag <x1> <y1> <x2> <y2>       Press at (x1,y1), move, release at (x2,y2)
  scroll <x> <y> <clicks>        Move + wheel scroll (positive=down, negative=up)
  type [--clipboard|--no-clipboard] [--paste-key <combo>] <text>
                                 Paste by default; keystrokes handle Fcitx/IBus
  key <combo>                    Send key combo, e.g. "ctrl+c" "alt+F4" "Return"
  clipboard get|set [text]       Read/write the X CLIPBOARD selection
  waitfor win <title> [--timeout <sec>]
                                 Block until a window matching <title> appears
  waitfor change <x> <y> [--timeout <sec>]
                                 Block until pixels change near (x,y)
  ui tree|find <text>|click <text>
                                 AT-SPI semantic tree / find / click (needs
                                 at-spi2-core; graceful error if missing).
                                 --app/--win/--roles scope the walk to one
                                 app/window/role set (--win takes id or title)
                                 find/click: --exact; click: --unique
  win search <name>              List windows matching name (id | geometry | title)
  win list                       List all visible windows (topmost first)
  win activate <id|name>         Activate (focus+raise) a window by id or title
  win geom <id|name>             Print geometry of a window id
  shot <out> [--win <id|name>] [--crop <WxH+X+Y>] [--delay <sec>]
             [--max-width <px>] [--quality <1-100>] [--mark <x,y>]
             [--grid [step]] [--dual <path>] [--dual-width <px>]
             [--cursor] [--no-view] [--since <prev.png>]
                                 Capture screen / window / region. A downscaled
                                 preview (<out>.view.jpg, 1280px) is written by
                                 default -- read that one, click --view on it,
                                 and skip the coordinate arithmetic.
                                 --cursor stamps the pointer position (import
                                 does not draw the cursor itself).
                                 --no-view skips the preview.
                                 --since keeps only the region changed vs
                                 prev.png ("delta: none" when identical);
                                 implies --no-view and needs ImageMagick.
                                 --grid overlays a coordinate grid labeled in screen
                                 coords (default step 200, auto-coarsens when dense).
  observe --win <id> <out>       Capture one window and list its AT-SPI controls
                                 Reports screenshot and tree separately; no focus change
  zoom <out.png> --shot-id <id> <WxH+X+Y>
                                 Crop the saved native image using preview coordinates;
                                 returns a new shot ID with the original expiry and window
                                 (requires a native-size main image and a new output file)
  act "<cmd> ; <cmd> ; ..."      Run several xctrl commands in one round-trip
                                 (steps: click/dclick/rclick/move/scroll/type/key/
                                 drag/sleep/pos/coord/win/clipboard/shot/waitfor/ui;
                                 stops at first failure; no ';' inside quoted text)
                                 `click view <x> <y>` uses the last shot's
                                 view coordinates instead of screen coordinates
  coord <x> <y> <scale> [off_x off_y]
                                 Convert image coords to screen coords
  coord --view <x> <y>           Same, using the last shot's view-scale/offset
  state                          Show the last shot's geometry and its age
  log [-n <count>] | log path    Recent action journal (JSONL, with exit codes)
Env: XCTRL_FAST=1                Shrink post-action pauses to 0.05s
     XCTRL_IBUS_DIRECT_ENGINE    Optional xkb: engine for IBus keystrokes
EOF
}

# --- help ---------------------------------------------------------------
case "$cmd" in
    ""|help|-h|--help)
        usage
        exit 0
        ;;
esac

# --- single-flight lock -------------------------------------------------
# Only pointer/keyboard/clipboard commands take the lock; read-only commands
# (shot/pos/coord/ui tree/log/check) stay lock-free so a screenshot never
# blocks behind a running macro.
if [ "$cmd" = click ] && click_json_requested "$@"; then
    exec 3>&1 1>&2
    click_json=1
fi
if [ "${XCTRL_LOCKED:-0}" != "1" ] && [ "${XCTRL_NO_LOCK:-0}" != "1" ] && command -v flock >/dev/null 2>&1; then
    case "$cmd:${1:-}" in
        move:*|click:*|dclick:*|rclick:*|drag:*|scroll:*|type:*|key:*|act:*|ui:click)
            mkdir -p "$STATE_DIR" 2>/dev/null || true
            if [ "$click_json" -eq 1 ]; then
                click_code=LOCK_FAILED
                { exec 9>"$LOCK_FILE"; } || die "cannot open the input lock; no click sent"
                flock -w "${XCTRL_LOCK_WAIT:-60}" 9 || die "cannot acquire the input lock; no click sent"
                click_code=INVALID_ARGUMENT
            else
                export XCTRL_LOCKED=1
                exec flock -w "${XCTRL_LOCK_WAIT:-60}" "$LOCK_FILE" "$SELF" "$cmd" "$@"
            fi
            ;;
    esac
fi

warn_wayland

case "$cmd" in
    check)
        echo "session: ${XDG_SESSION_TYPE:-unknown}  desktop: ${XDG_CURRENT_DESKTOP:-unknown}  display: ${DISPLAY:-unset}"
        missing=0
        if command -v xdotool >/dev/null 2>&1; then
            echo "tool ok : xdotool ($(command -v xdotool))"
        else
            echo "tool MISSING: xdotool"
            missing=1
        fi
        if [ -n "$IM_MODE" ]; then
            echo "imagemagick: $IM_MODE"
        elif [ "$HAS_FFMPEG" -eq 1 ] && [ "${XCTRL_NO_FFMPEG:-0}" != "1" ]; then
            echo "imagemagick: MISSING (ffmpeg fallback active: shot/verify/waitfor work; --grid/--mark/--cursor do not)"
        else
            echo "tool MISSING: ImageMagick (import/identify, or magick) and no usable ffmpeg fallback"
            missing=1
        fi
        if [ "$HAS_FFMPEG" -eq 1 ]; then
            if [ "${XCTRL_NO_FFMPEG:-0}" = "1" ]; then
                echo "tool opt: ffmpeg ($(command -v ffmpeg)) — disabled by XCTRL_NO_FFMPEG=1"
            else
                echo "tool opt: ffmpeg ($(command -v ffmpeg))"
            fi
        fi
        for t in xclip xsel; do
            if command -v "$t" >/dev/null 2>&1; then
                echo "tool opt: $t ($(command -v "$t"))"
            fi
        done
        # Geometry probing goes through xdotool; without it the X server is
        # not necessarily broken, so don't blame DISPLAY and send the user
        # chasing the wrong problem.
        if command -v xdotool >/dev/null 2>&1; then
            geom=$(screen_geometry)
            if [ -n "$geom" ]; then
                echo "screen: $geom  ($DISPLAY reachable)"
            else
                echo "ERROR: cannot talk to X display '${DISPLAY}' (is it X11? is DISPLAY correct?)"
                missing=1
            fi
        fi
        # semantic features (ui tree/find/click) need the AT-SPI bus
        a11y="unknown"
        if [ -x /usr/bin/python3 ]; then
            a11y=$(/usr/bin/python3 -c '
from gi.repository import Gio
try:
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    bus.call_sync("org.a11y.Bus", "/org/a11y/bus", "org.freedesktop.DBus.Peer",
                  "Ping", None, None, Gio.DBusCallFlags.NONE, 2000, None)
    print("ok")
except Exception:
    print("off")
' 2>/dev/null || echo "unknown")
        fi
        case "$a11y" in
            ok)
                echo "accessibility: ok  (ui tree/find/click available)" ;;
            off)
                echo "accessibility: off (ui commands unavailable; enable with: sudo apt install at-spi2-core; other commands unaffected)" ;;
            *)
                echo "accessibility: unknown (/usr/bin/python3 with gi bindings not found; ui commands may not work)" ;;
        esac
        if [ "$missing" -ne 0 ]; then
            {
                echo ""
                if ! command -v xdotool >/dev/null 2>&1; then
                    echo "xdotool is required for every pointer/keyboard command:"
                    install_hint xdotool
                fi
                if [ -z "$IM_MODE" ] && [ "$HAS_FFMPEG" -eq 0 ]; then
                    echo "a capture backend is required — install either one:"
                    install_hint imagemagick ffmpeg
                    echo "  note: imagemagick = full features; ffmpeg alone = no --grid/--mark/--cursor"
                fi
                echo "  after installing, re-run: $SELF check"
            } >&2
            exit 2
        fi
        ;;

    pos)
        require_x11
        xdotool getmouselocation
        ;;

    move)
        [ $# -ge 2 ] || die "usage: move <x> <y>"
        require_x11
        warp "$1" "$2" || die "mousemove failed at ($1,$2)"
        ;;

    click)
        pargs=(); verify=0; fromview=0; dryrun=0; shot_id=""
        expect_mode=""; expect_pattern=""; expect_timeout=3; timeout_set=0
        while [ $# -gt 0 ]; do
            case "$1" in
                --json) shift ;;
                --verify) verify=1; shift ;;
                --view|--last) fromview=1; shift ;;
                --shot-id) [ $# -ge 2 ] && [ -n "$2" ] || die "--shot-id needs a value"; shot_id="$2"; fromview=1; shift 2 ;;
                --expect-win|--expect-win-gone)
                    [ -z "$expect_mode" ] || die "specify only one expected window condition"
                    [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a window title regex"
                    expect_mode=new; [ "$1" != --expect-win-gone ] || expect_mode=gone
                    expect_pattern="$2"; shift 2 ;;
                --timeout) [ $# -ge 2 ] || die "--timeout needs a value"; expect_timeout="$2"; timeout_set=1; shift 2 ;;
                --dry-run) dryrun=1; shift ;;
                *) pargs+=("$1"); shift ;;
            esac
        done
        [ ${#pargs[@]} -ge 2 ] && [ ${#pargs[@]} -le 3 ] || die "usage: click <x> <y> [button] (see --help for options)"
        x="${pargs[0]}"; y="${pargs[1]}"; btn="${pargs[2]:-1}"
        if [ "$click_json" -eq 1 ] || [ "$verify" -eq 1 ]; then
            [[ "$x" =~ ^-?[0-9]{1,9}$ && "$y" =~ ^-?[0-9]{1,9}$ ]] || die "click needs integer coordinates"
        fi
        if [ -n "$expect_mode" ]; then
            [ "$verify" -eq 0 ] || die "use either --verify or an expected window condition"
            [[ "$expect_timeout" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--timeout must be a number (0–60 seconds)"
            wait_ms=$(awk -v t="$expect_timeout" 'BEGIN {if (t>60) exit 1; printf "%d", t*1000}') \
                || die "--timeout must be between 0 and 60 seconds"
            regex_rc=0; LC_ALL=C grep -E -- "$expect_pattern" </dev/null >/dev/null 2>&1 || regex_rc=$?
            [ "$regex_rc" -le 1 ] || die "invalid window title regex: $expect_pattern"
        elif [ "$timeout_set" -eq 1 ]; then
            die "click --timeout requires --expect-win or --expect-win-gone"
        fi
        case "$btn" in 1|2|3) ;; *) die "button must be 1, 2 or 3" ;; esac
        if [ -n "$expect_mode" ]; then verification=window; elif [ "$verify" -eq 1 ]; then verification=pixels; fi
        if [ "$fromview" -eq 1 ]; then
            click_code=STALE_SHOT
            [ -f "$STATE_FILE" ] || die "--view: no previous shot recorded (run shot first)"
            state_load
            _age=$(( $(date +%s) - ${XCTRL_TS:-0} ))
            if [ -n "$shot_id" ]; then
                [ "$shot_id" = "${XCTRL_SHOT_ID:-}" ] || die "--shot-id: screenshot was replaced or is unknown; take a fresh shot"
                [ "$_age" -ge 0 ] && [ "$_age" -le 300 ] && [ -s "${XCTRL_VIEW:-$XCTRL_OUT}" ] \
                    || die "--shot-id: screenshot is stale or missing"
                [[ "${XCTRL_IMAGE_SIZE:-}" =~ ^[1-9][0-9]*x[1-9][0-9]*$ && "${XCTRL_SOURCE_SIZE:-}" =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]] \
                    || die "--shot-id: screenshot geometry unavailable; take a fresh shot"
                local_size="$XCTRL_IMAGE_SIZE"; source_size="$XCTRL_SOURCE_SIZE"
                is_uint "$x" && is_uint "$y" || { click_code=INVALID_ARGUMENT; die "--shot-id: expected non-negative image coordinates"; }
                click_code=OUTSIDE_IMAGE
                read -r x y < <(awk -v x="$x" -v y="$y" -v iw="${local_size%x*}" -v ih="${local_size#*x}" \
                    -v sw="${source_size%x*}" -v sh="${source_size#*x}" -v ox="$XCTRL_OFF_X" -v oy="$XCTRL_OFF_Y" \
                    'BEGIN {if (x>=iw || y>=ih) exit 1; printf "%d %d\n", ox+x*sw/iw, oy+y*sh/ih}') \
                    || die "--shot-id: coordinates are outside the screenshot"
                click_code=STALE_SHOT
                current_screen=$(screen_geometry)
                [ -n "$current_screen" ] && [ "$current_screen" = "${XCTRL_SCREEN_SIZE:-}" ] \
                    || die "--shot-id: screen geometry changed; take a fresh shot"
                click_code=OUTSIDE_SCREEN
                [ "$x" -ge 0 ] && [ "$y" -ge 0 ] && [ "$x" -lt "${current_screen%x*}" ] && [ "$y" -lt "${current_screen#*x}" ] \
                    || die "--shot-id: target is outside the screen"
                if [ -n "${XCTRL_SHOT_WINDOW:-}" ]; then
                    click_code=TARGET_CHANGED
                    live_geom=$(xdotool getwindowgeometry --shell "$XCTRL_SHOT_WINDOW" 2>/dev/null) \
                        && [ -n "$live_geom" ] && [ "$live_geom" = "${XCTRL_WINDOW_GEOM:-}" ] \
                        || die "--shot-id: target window moved, resized or closed; take a fresh shot"
                fi
                echo "shot $shot_id -> screen ($x,$y)"
            else
                if [ -z "$XCTRL_VIEW" ]; then
                    echo "WARN: last shot produced no view image; treating coords as native" >&2
                elif [ ! -f "$XCTRL_VIEW" ]; then
                    echo "WARN: view image is gone ($XCTRL_VIEW) — coordinates may be stale, re-shoot to be safe" >&2
                elif [ "$_age" -gt 300 ]; then
                    echo "WARN: last shot is ${_age}s old — re-shoot if the screen changed" >&2
                fi
                cvx="$x"; cvy="$y"
                x=$(awk -v v="$cvx" -v s="$XCTRL_VIEW_SCALE" -v o="$XCTRL_OFF_X" 'BEGIN { printf "%d", o + v*s }')
                y=$(awk -v v="$cvy" -v s="$XCTRL_VIEW_SCALE" -v o="$XCTRL_OFF_Y" 'BEGIN { printf "%d", o + v*s }')
                echo "view ($cvx,$cvy) @${XCTRL_VIEW_SCALE} -> screen ($x,$y)"
            fi
        fi
        if [ "$click_json" -eq 1 ] || [ "$verify" -eq 1 ]; then
            # Normalize decimal screen coordinates before any Bash arithmetic (08 is not octal).
            click_code=INVALID_ARGUMENT
            read -r x y < <(awk -v x="$x" -v y="$y" 'BEGIN {printf "%d %d\n", x,y}') \
                || die "click needs integer screen coordinates"
        fi
        if [ "$dryrun" -eq 1 ]; then
            click_code=DRY_RUN
            echo "dry-run: would click ($x,$y) button $btn — nothing moved, nothing clicked"
            exit 0
        fi
        require_x11
        click_code=POINTER_MOVE_FAILED
        warp "$x" "$y" || die "mousemove failed at ($x,$y)"
        before_windows=""
        if [ -n "$expect_mode" ]; then
            click_code=EXPECT_PREFLIGHT_FAILED
            before_windows=$(visible_windows "$expect_pattern") || die "cannot query initial window state; no click sent"
            if [ "$expect_mode" = gone ] && [ -z "$before_windows" ]; then
                die "no visible window matches '$expect_pattern' before click; no click sent"
            fi
        fi
        if [ "$verify" -eq 1 ]; then
            # Only capture a small region around the click point: full-screen
            # 4K captures twice would make --verify take >15s.
            click_code=BASELINE_FAILED
            sg=$(screen_geometry); sw=${sg%x*}; sh=${sg#*x}
            [[ "$sg" =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]] || die "verify: screen geometry unavailable"
            rw=$(( sw < 240 ? sw : 240 )); rh=$(( sh < 240 ? sh : 240 ))
            rx=$(( x - rw / 2 )); ry=$(( y - rh / 2 ))
            [ "$rx" -lt 0 ] && rx=0
            [ "$ry" -lt 0 ] && ry=0
            if [ -n "$sw" ] && [ $(( rx + rw )) -gt "$sw" ]; then rx=$(( sw - rw )); fi
            if [ -n "$sh" ] && [ $(( ry + rh )) -gt "$sh" ]; then ry=$(( sh - rh )); fi
            [ "$rx" -lt 0 ] && rx=0
            [ "$ry" -lt 0 ] && ry=0
            # Baseline after hover, before the click. Pixel diffs remain advisory.
            sleep 0.15
            bf=$(mktemp "${TMPDIR:-/tmp}/xctrl_vfy_b_XXXXXX.png") || die "verify: cannot create baseline file"
            grab_region "$bf" "$rw" "$rh" "$rx" "$ry" \
                || { rm -f "$bf"; die "verify: before-capture failed"; }
        fi
        # Recheck after the hover/baseline, immediately before injecting the click.
        if [ -n "$shot_id" ] && [ -n "${XCTRL_SHOT_WINDOW:-}" ]; then
            click_code=TARGET_CHANGED
            live_geom=$(xdotool getwindowgeometry --shell "$XCTRL_SHOT_WINDOW" 2>/dev/null) \
                && [ "$live_geom" = "$XCTRL_WINDOW_GEOM" ] && pointer_hits_window "$XCTRL_SHOT_WINDOW" "$x" "$y" \
                || { [ "$verify" -eq 0 ] || rm -f "$bf"; die "--shot-id: target window changed or is not under the pointer; no click sent"; }
        fi
        click_code=DISPATCH_UNKNOWN; action_sent=null
        xdotool click --delay 60 "$btn" || { [ "$verify" -eq 0 ] || rm -f "$bf"; die "click command failed at ($x,$y); delivery is unknown"; }
        action_sent=true; click_code=SENT
        if [ -n "$expect_mode" ]; then
            wait_rc=0
            wait_click_window "$expect_mode" "$expect_pattern" "$before_windows" "$(( $(date +%s%3N) + wait_ms ))" || wait_rc=$?
            case "$wait_rc" in
                0) verified=true; click_code=WINDOW_CONDITION_MET ;;
                1) verified=false; click_code=EXPECT_TIMEOUT
                   die "click was sent, but expected window condition was not observed for '$expect_pattern'; inspect before retrying" ;;
                *) click_code=EXPECT_QUERY_FAILED
                   die "click was sent, but the expected window condition could not be queried for '$expect_pattern'; inspect before retrying" ;;
            esac
        elif [ "$verify" -eq 1 ]; then
            click_code=AFTER_CAPTURE_FAILED
            pause 0.5
            af=$(mktemp "${TMPDIR:-/tmp}/xctrl_vfy_a_XXXXXX.png") || { rm -f "$bf"; die "click was sent, but verify: cannot create after-capture file"; }
            grab_region "$af" "$rw" "$rh" "$rx" "$ry" \
                || { rm -f "$bf" "$af"; die "click was sent, but verify: after-capture failed"; }
            if [ -z "$IM_MODE" ]; then
                if ff_differs "$bf" "$af"; then
                    verified=true; click_code=PIXELS_CHANGED
                    echo "verify: ok — pixels changed near ($x,$y) (byte-level diff; ImageMagick absent)"
                else
                    verified=false; click_code=NO_PIXEL_CHANGE
                    echo "WARN verify: NO pixel change near ($x,$y) — click may have missed; re-screenshot to confirm" >&2
                fi
                rm -f "$bf" "$af"
            else
                ae=$(im_compare -metric AE "$bf" "$af" null: 2>&1 || true)
                rm -f "$bf" "$af"
                # compare may print scientific notation for large counts (e.g. 2.02e+08)
                raw="${ae%% *}"
                if printf '%s' "$raw" | LC_ALL=C grep -qE '^[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$'; then
                    ae_num=$(awk -v v="$raw" 'BEGIN { printf "%d", v + 0 }')
                    case "$ae_num" in
                        0)
                            verified=false; click_code=NO_PIXEL_CHANGE
                            echo "WARN verify: NO pixel change near ($x,$y) — click may have missed; re-screenshot to confirm" >&2 ;;
                        *)
                            verified=true; click_code=PIXELS_CHANGED
                            echo "verify: ok — $ae_num px changed near ($x,$y)" ;;
                    esac
                else
                    click_code=PIXEL_COMPARE_UNKNOWN
                    echo "verify: inconclusive near ($x,$y) (compare: $ae) — take a screenshot to confirm"
                fi
            fi
        else
            pause 0.3
        fi
        ;;

    dclick)
        [ $# -ge 2 ] || die "usage: dclick <x> <y>"
        require_x11
        warp "$1" "$2" || die "mousemove failed at ($1,$2)"
        xdotool click --repeat 2 --delay 120 1 || die "double click failed at ($1,$2)"
        pause 0.3
        ;;

    rclick)
        [ $# -ge 2 ] || die "usage: rclick <x> <y>"
        require_x11
        warp "$1" "$2" || die "mousemove failed at ($1,$2)"
        xdotool click 3 || die "right click failed at ($1,$2)"
        pause 0.3
        ;;

    drag)
        [ $# -ge 4 ] || die "usage: drag <x1> <y1> <x2> <y2>"
        require_x11
        warp "$1" "$2" || die "mousemove failed at ($1,$2)"
        xdotool mousedown 1 || die "mousedown failed at ($1,$2)"
        warp "$3" "$4" || { xdotool mouseup 1; die "mousemove failed at ($3,$4)"; }
        xdotool mouseup 1 || die "mouseup failed at ($3,$4)"
        pause 0.3
        ;;

    scroll)
        [ $# -ge 3 ] || die "usage: scroll <x> <y> <clicks>  (positive=wheel down, negative=wheel up)"
        [[ "$3" =~ ^-?[0-9]+$ ]] || die "clicks must be a signed integer"
        [ "$3" -ne 0 ] || die "clicks must not be 0"
        require_x11
        warp "$1" "$2" || die "mousemove failed at ($1,$2)"
        if [ "$3" -gt 0 ]; then
            xdotool click --repeat "$3" --delay 60 5 || die "scroll down failed at ($1,$2)"
        else
            n=$(( 0 - $3 ))
            xdotool click --repeat "$n" --delay 60 4 || die "scroll up failed at ($1,$2)"
        fi
        pause 0.2
        ;;

    act)
        [ $# -ge 1 ] || die 'usage: act "<cmd> [args] ; <cmd> [args] ; ..."  (steps: click/dclick/rclick/move/scroll/type/key/drag/sleep/shot/waitfor/ui; ";" inside quoted text is not supported)'
        stepno=0
        rest="$1"
        while [ -n "$rest" ]; do
            step="${rest%%;*}"
            if [ "$step" = "$rest" ]; then rest=""; else rest="${rest#*;}"; fi
            # trim leading/trailing whitespace
            step="${step#"${step%%[![:space:]]*}"}"
            step="${step%"${step##*[![:space:]]}"}"
            [ -n "$step" ] || continue
            stepno=$(( stepno + 1 ))
            # Split with read (no eval, no globbing): text containing $(...) or
            # backticks is passed through literally and can never be executed.
            read -r -a sargv <<< "$step"
            [ "${#sargv[@]}" -gt 0 ] || continue
            scmd="${sargv[0]}"
            case "$scmd" in
                sleep)
                    sleep "${sargv[1]:-1}" || die "act: step $stepno (sleep) failed"
                    ;;
                click|dclick|rclick)
                    # `click view <x> <y>` takes coordinates measured on the
                    # last screenshot's view image. Without this the caller has
                    # to convert by hand before writing the macro -- the single
                    # most error-prone step in a multi-step action.
                    if [ "${sargv[1]:-}" = "view" ] || [ "${sargv[1]:-}" = "--view" ]; then
                        [ -f "$STATE_FILE" ] || die "act: step $stepno uses 'view' but no screenshot was taken yet"
                        state_load
                        avx="${sargv[2]:-}"; avy="${sargv[3]:-}"
                        is_uint "$avx" && is_uint "$avy" \
                            || die "act: step $stepno: click view <x> <y> needs integer coordinates"
                        asx=$(awk -v v="$avx" -v s="$XCTRL_VIEW_SCALE" -v o="$XCTRL_OFF_X" 'BEGIN { printf "%d", o + v*s }')
                        asy=$(awk -v v="$avy" -v s="$XCTRL_VIEW_SCALE" -v o="$XCTRL_OFF_Y" 'BEGIN { printf "%d", o + v*s }')
                        echo "act: step $stepno view ($avx,$avy) -> screen ($asx,$asy)"
                        XCTRL_IN_ACT=1 "$0" "$scmd" "$asx" "$asy" "${sargv[@]:4}" \
                            || die "act: step $stepno failed: $step (-> $asx,$asy)"
                    else
                        XCTRL_IN_ACT=1 "$0" "$scmd" "${sargv[@]:1}" \
                            || die "act: step $stepno failed: $step"
                    fi
                    ;;
                move|scroll|type|key|drag|pos|coord|win|clipboard|shot|waitfor|ui)
                    XCTRL_IN_ACT=1 "$0" "$scmd" "${sargv[@]:1}" \
                        || die "act: step $stepno failed: $step"
                    ;;
                *)
                    die "act: unknown step command '$scmd' (step $stepno: $step)"
                    ;;
            esac
        done
        echo "act: done ($stepno step(s))"
        ;;

    waitfor)
        mode="${1:-}"; shift || true
        wtimeout=10
        pargs=()
        while [ $# -gt 0 ]; do
            case "$1" in
                --timeout) [ $# -ge 2 ] || die "--timeout needs a value"; wtimeout="$2"; shift 2 ;;
                *) pargs+=("$1"); shift ;;
            esac
        done
        case "$wtimeout" in ''|*[!0-9.]*) die "--timeout must be a number" ;; esac
        # deadline arithmetic needs integers: round fractional timeouts up
        wtimeout=$(awk -v t="$wtimeout" 'BEGIN { printf "%d", (t == int(t)) ? t : int(t) + 1 }')
        require_x11
        deadline=$(( $(date +%s) + wtimeout ))
        case "$mode" in
            win)
                [ ${#pargs[@]} -ge 1 ] || die "usage: waitfor win <title> [--timeout <sec>]"
                title="${pargs[0]}"
                while :; do
                    hit=$(xdotool search --name "$title" 2>/dev/null | head -n 1 || true)
                    if [ -n "$hit" ]; then
                        echo "matched: window $hit ($(xdotool getwindowname "$hit" 2>/dev/null))"
                        exit 0
                    fi
                    [ "$(date +%s)" -lt "$deadline" ] || { echo "ERROR: timeout after ${wtimeout}s waiting for window '$title'" >&2; exit 1; }
                    sleep 0.3
                done
                ;;
            change)
                [ ${#pargs[@]} -ge 2 ] || die "usage: waitfor change <x> <y> [--timeout <sec>]"
                x="${pargs[0]}"; y="${pargs[1]}"
                sg=$(screen_geometry); sw=${sg%x*}; sh=${sg#*x}
                rw=240; rh=240
                rx=$(( x - rw / 2 )); ry=$(( y - rh / 2 ))
                [ "$rx" -lt 0 ] && rx=0
                [ "$ry" -lt 0 ] && ry=0
                if [ -n "$sw" ] && [ $(( rx + rw )) -gt "$sw" ]; then rx=$(( sw - rw )); fi
                if [ -n "$sh" ] && [ $(( ry + rh )) -gt "$sh" ]; then ry=$(( sh - rh )); fi
                [ "$rx" -lt 0 ] && rx=0
                [ "$ry" -lt 0 ] && ry=0
                base=$(mktemp /tmp/xctrl_wf_b_XXXXXX.png)
                grab_region "$base" "$rw" "$rh" "$rx" "$ry" \
                    || { rm -f "$base"; die "waitfor: baseline capture failed"; }
                cur=$(mktemp /tmp/xctrl_wf_c_XXXXXX.png)
                while :; do
                    grab_region "$cur" "$rw" "$rh" "$rx" "$ry" \
                        || { rm -f "$base" "$cur"; die "waitfor: capture failed"; }
                    if [ -z "$IM_MODE" ]; then
                        if ff_differs "$base" "$cur"; then
                            rm -f "$base" "$cur"
                            echo "changed: pixels near ($x,$y) (byte-level diff; ImageMagick absent)"
                            exit 0
                        fi
                    else
                        ae=$(im_compare -metric AE "$base" "$cur" null: 2>&1 || true)
                        raw="${ae%% *}"
                        if printf '%s' "$raw" | LC_ALL=C grep -qE '^[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$'; then
                            ae_num=$(awk -v v="$raw" 'BEGIN { printf "%d", v + 0 }')
                            if [ "$ae_num" -gt 0 ]; then
                                rm -f "$base" "$cur"
                                echo "changed: $ae_num px near ($x,$y)"
                                exit 0
                            fi
                        fi
                    fi
                    [ "$(date +%s)" -lt "$deadline" ] || { rm -f "$base" "$cur"; echo "ERROR: timeout after ${wtimeout}s waiting for change near ($x,$y)" >&2; exit 1; }
                    sleep 0.3
                done
                ;;
            *)
                die "usage: waitfor win <title> | waitfor change <x> <y> [--timeout <sec>]" ;;
        esac
        ;;

    type)
        use_clip=1; paste_key="ctrl+v"
        while [ $# -gt 0 ]; do
            case "$1" in
                --clipboard) use_clip=1; shift ;;
                --no-clipboard) use_clip=0; shift ;;
                --paste-key)
                    [ $# -ge 2 ] || die "--paste-key needs a value"
                    paste_key="$2"; shift 2 ;;
                --) shift; break ;;
                -*) die "unknown type option: $1" ;;
                *) break ;;
            esac
        done
        [ $# -ge 1 ] || die "usage: type [--clipboard|--no-clipboard] [--paste-key <combo>] <text>"
        text="$1"
        require_x11
        if [ "$use_clip" = "1" ]; then
            paste_text "$text" "$paste_key"
        else
            type_keystrokes "$text"
        fi
        ;;

    key)
        [ $# -ge 1 ] || die "usage: key <combo>  e.g. ctrl+c / Return / alt+F4"
        require_x11
        xdotool key --delay 60 -- "$1" || die "key '$1' failed (use X keysym names: Return, Escape, Tab, super ...)"
        pause 0.2
        ;;

    clipboard)
        sub="${1:-}"; shift || true
        clipper=""
        if command -v xclip >/dev/null 2>&1; then
            clipper="xclip"
        elif command -v xsel >/dev/null 2>&1; then
            clipper="xsel"
        else
            die "need xclip or xsel (sudo apt install xclip)"
        fi
        case "$sub" in
            get)
                if [ "$clipper" = "xclip" ]; then
                    timeout 2 xclip -selection clipboard -o 2>/dev/null || die "cannot read clipboard (empty or non-text owner?)"
                else
                    timeout 2 xsel --clipboard --output 2>/dev/null || die "cannot read clipboard (empty or non-text owner?)"
                fi
                ;;
            set)
                if [ "$clipper" = "xclip" ]; then
                    if [ $# -ge 1 ]; then printf '%s' "$1" | xclip -selection clipboard -i >/dev/null 2>&1; else xclip -selection clipboard -i >/dev/null 2>&1; fi \
                        || die "cannot write clipboard"
                else
                    if [ $# -ge 1 ]; then printf '%s' "$1" | xsel --clipboard --input >/dev/null 2>&1; else xsel --clipboard --input >/dev/null 2>&1; fi \
                        || die "cannot write clipboard"
                fi
                echo "clipboard set ($clipper)"
                ;;
            *) die "usage: clipboard get | clipboard set [text]  (set without text reads stdin)" ;;
        esac
        ;;

    ui)
        sub="${1:-}"; shift || true
        uidump="$SKILL_DIR/scripts/uidump.py"
        [ -f "$uidump" ] || die "uidump.py not found next to xctrl.sh"
        need_tool /usr/bin/python3
        # --win accepts an X11 id; AT-SPI only knows titles, so translate first
        ui_wid=""; win_seen=0
        uargs=()
        while [ $# -gt 0 ]; do
            case "$1" in
                --win)
                    [ $# -ge 2 ] || die "--win needs a value"
                    [ "$win_seen" -eq 0 ] || die "ui: specify --win only once"
                    win_seen=1
                    wv="$2"
                    case "$wv" in
                        ''|*[!0-9]*) : ;;
                        *) ui_wid="$wv"; need_tool xdotool
                           wv=$(xdotool getwindowname "$wv" 2>/dev/null || true)
                           [ -n "$wv" ] || die "ui: window id '$2' has no title" ;;
                    esac
                    uargs+=(--win "$wv"); shift 2 ;;
                --window-pid) die "ui: use --win with the window ID" ;;
                --) uargs+=("$@"); break ;;
                *) uargs+=("$1"); shift ;;
            esac
        done
        case "$sub" in
            tree)
                exec /usr/bin/python3 "$uidump" tree "${uargs[@]}"
                ;;
            find)
                [ ${#uargs[@]} -ge 1 ] || die "usage: ui find <name-substring> [--app s] [--win s] [--roles r1,r2]"
                exec /usr/bin/python3 "$uidump" find "${uargs[@]}"
                ;;
            click)
                [ ${#uargs[@]} -ge 1 ] || die "usage: ui click <name> [--exact] [--unique] [--app s] [--win s]"
                require_x11
                if [ -n "$ui_wid" ]; then
                    ui_pid=$(xdotool getwindowpid "$ui_wid" 2>/dev/null) && is_uint "$ui_pid" \
                        || die "ui click: window PID unavailable; use a window screenshot instead"
                    ui_geom=$(xdotool getwindowgeometry --shell "$ui_wid" 2>/dev/null) \
                        || die "ui click: target window disappeared"
                    uargs=(--window-pid "$ui_pid" "${uargs[@]}")
                fi
                center=$(/usr/bin/python3 "$uidump" pick "${uargs[@]}") || exit $?
                [[ "$center" =~ ^-?[0-9]+\ -?[0-9]+$ ]] || die "ui click: no valid center; no click sent"
                read -r cx cy <<<"$center"
                warp "$cx" "$cy" || die "mousemove failed at ($cx,$cy)"
                if [ -n "$ui_wid" ]; then
                    [ "$(xdotool getwindowgeometry --shell "$ui_wid" 2>/dev/null)" = "$ui_geom" ] \
                        && [ "$(xdotool getwindowname "$ui_wid" 2>/dev/null)" = "$wv" ] \
                        && [ "$(xdotool getwindowpid "$ui_wid" 2>/dev/null)" = "$ui_pid" ] \
                        && pointer_hits_window "$ui_wid" "$cx" "$cy" \
                        || die "ui click: target window changed or is not under the pointer; no click sent"
                fi
                echo "ui click: screen ($cx,$cy)"
                xdotool click --delay 60 1 || die "click command failed at ($cx,$cy); delivery is unknown"
                pause 0.3
                ;;
            *) die "usage: ui tree | ui find <text> | ui click <text>" ;;
        esac
        ;;

    win)
        sub="${1:-}"; shift || true
        require_x11
        case "$sub" in
            list)
                ids=$(xdotool search --onlyvisible --name '' 2>/dev/null || true)
                [ -n "$ids" ] || { echo "no visible windows" >&2; exit 4; }
                for id in $ids; do
                    geom=$(xdotool getwindowgeometry "$id" 2>/dev/null | tr '\n' ' ')
                    name=$(xdotool getwindowname "$id" 2>/dev/null || true)
                    echo "$id | $geom| $name"
                done
                ;;
            search)
                [ $# -ge 1 ] || die "usage: win search <name>"
                ids=$(xdotool search --name "$1" 2>/dev/null || true)
                [ -n "$ids" ] || { echo "no window matched: $1" >&2; exit 4; }
                for id in $ids; do
                    geom=$(xdotool getwindowgeometry "$id" 2>/dev/null | tr '\n' ' ')
                    name=$(xdotool getwindowname "$id" 2>/dev/null || true)
                    echo "$id | $geom| $name"
                done
                ;;
            activate)
                [ $# -ge 1 ] || die "usage: win activate <id|name>"
                id=$(resolve_win_id "$1")
                [ -n "$id" ] || { echo "ERROR: no window matched '$1'" >&2; exit 4; }
                if ! xdotool windowactivate --sync "$id" 2>/dev/null; then
                    # Some WMs lack EWMH _NET_ACTIVE_WINDOW; fall back to focus+raise.
                    xdotool windowfocus "$id" 2>/dev/null && xdotool windowraise "$id" 2>/dev/null \
                        || die "activate failed for window $id"
                fi
                echo "activated $id ($(xdotool getwindowname "$id" 2>/dev/null))"
                ;;
            geom)
                [ $# -ge 1 ] || die "usage: win geom <id|name>"
                id=$(resolve_win_id "$1")
                [ -n "$id" ] || { echo "ERROR: no window matched '$1'" >&2; exit 4; }
                xdotool getwindowgeometry "$id"
                ;;
            *) die "usage: win search|activate|geom ..." ;;
        esac
        ;;

    observe)
        [ "$#" -eq 3 ] && [ "$1" = --win ] && [[ "$2" =~ ^[1-9][0-9]{0,9}$ ]] \
            || die "usage: observe --win <numeric X11 id> <out>"
        require_x11
        wid="$2"; out="$3"
        geom=$(xdotool getwindowgeometry --shell "$wid" 2>/dev/null) \
            || die "observe: target window not found"
        title=$(xdotool getwindowname "$wid" 2>/dev/null) || title=""
        pid=$(xdotool getwindowpid "$wid" 2>/dev/null) || pid=""
        printf 'window: %s  title: %q\n' "$wid" "$title"
        shot_rc=0; tree_rc=1
        "$SELF" shot "$out" --win "$wid" || shot_rc=$?
        if [ "$shot_rc" -eq 0 ]; then echo 'screenshot: ok'; else echo 'screenshot: unavailable'; fi
        if [ -n "$title" ] && [[ "$pid" =~ ^[1-9][0-9]*$ ]] && [ -x /usr/bin/python3 ]; then
            if controls=$(timeout 5 /usr/bin/python3 "$SKILL_DIR/scripts/uidump.py" observe "$pid" "$title") \
                    && [ "$(xdotool getwindowgeometry --shell "$wid" 2>/dev/null)" = "$geom" ] \
                    && [ "$(xdotool getwindowname "$wid" 2>/dev/null)" = "$title" ] \
                    && [ "$(xdotool getwindowpid "$wid" 2>/dev/null)" = "$pid" ]; then
                printf 'tree: ok\n%s\n' "$controls"
                tree_rc=0
            fi
        fi
        [ "$tree_rc" -eq 0 ] || echo 'tree: unavailable (no unique AT-SPI frame, query failed, or window changed)'
        [ "$shot_rc" -eq 0 ] || [ "$tree_rc" -eq 0 ] || exit "$shot_rc"
        ;;

    shot)
        [ $# -ge 1 ] || die "usage: shot <out> [--win <id|name>] [--crop <WxH+X+Y>] [--delay <sec>] [--max-width <px>] [--quality <1-100>] [--mark <x,y>] [--grid [step]] [--since <prev.png>]"
        out="$1"; shift
        win_id=""; crop=""; delay=0; maxw=0; quality=85; mark=""; grid=0
        dual=""; dualw=1280; cursor=0; noview=0; since=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --win)       [ $# -ge 2 ] || die "--win needs a value";        win_id="$2";  shift 2 ;;
                --crop)      [ $# -ge 2 ] || die "--crop needs a value";       crop="$2";    shift 2 ;;
                --delay)     [ $# -ge 2 ] || die "--delay needs a value";      delay="$2";   shift 2 ;;
                --max-width) [ $# -ge 2 ] || die "--max-width needs a value";  maxw="$2";    shift 2 ;;
                --quality)   [ $# -ge 2 ] || die "--quality needs a value";    quality="$2"; shift 2 ;;
                --mark)      [ $# -ge 2 ] || die "--mark needs a value";       mark="$2";    shift 2 ;;
                --dual)      [ $# -ge 2 ] || die "--dual needs a value";       dual="$2";    shift 2 ;;
                --dual-width)
                             [ $# -ge 2 ] || die "--dual-width needs a value"; dualw="$2";   shift 2 ;;
                --cursor)    cursor=1; shift ;;
                --no-view)   noview=1; shift ;;
                --since)     [ $# -ge 2 ] || die "--since needs a value";      since="$2";   shift 2 ;;
                --grid)
                    grid=200
                    shift
                    if [ $# -gt 0 ] && [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]; then grid="$1"; shift; fi ;;
                *) die "unknown shot option: $1" ;;
            esac
        done
        is_uint "$maxw" || die "--max-width must be an integer"
        is_uint "$dualw" || die "--dual-width must be an integer"
        [ -z "$dual" ] || mkdir -p "$(dirname "$dual")"
        is_uint "$delay" || die "--delay must be a number of seconds"
        is_uint "$maxw" || die "--max-width must be an integer"
        is_uint "$quality" || die "--quality must be an integer (1-100)"
        [ "$quality" -ge 1 ] && [ "$quality" -le 100 ] || die "--quality must be 1-100"
        # `import` never draws the pointer; --cursor stamps it from xdotool.
        if [ "$cursor" -eq 1 ]; then
            if [ -n "$win_id" ]; then
                echo "WARN: --cursor ignored with --win (window capture is pointer-relative)" >&2
            else
                eval "$(xdotool getmouselocation --shell 2>/dev/null)" || true
                if is_uint "${X:-}" && is_uint "${Y:-}"; then
                    mark="$X,$Y"
                else
                    echo "WARN: --cursor could not read pointer position" >&2
                fi
            fi
        fi
        if [ -n "$mark" ]; then
            [[ "$mark" =~ ^-?[0-9]+,-?[0-9]+$ ]] || die "--mark must be <screen_x>,<screen_y>"
            [ -z "$win_id" ] || die "--mark is not supported with --win (use full-screen or --crop)"
            if [ -n "$crop" ]; then
                [[ "$crop" =~ ^[0-9]+x[0-9]+[+-][0-9]+[+-][0-9]+$ ]] || die "--mark with --crop needs an explicit +X+Y offset"
            fi
        fi
        if [ -n "$since" ]; then
            [ -z "$mark" ] || die "--since is not supported with --mark"
            [ "$cursor" -eq 0 ] || die "--since is not supported with --cursor"
            [ "$grid" -eq 0 ] || die "--since is not supported with --grid"
            # A delta image spans only the changed region, so the view/state
            # math (which assumes the view spans the whole capture) cannot
            # apply; keep the previous --view state untouched instead.
            noview=1; dual=""
            [ -n "$IM_MODE" ] || die "--since diffs with ImageMagick and needs it (import/identify, or magick); on ffmpeg-only boxes re-shoot the full frame"
        fi
        # Overlays are drawn with ImageMagick. Fail here rather than after a
        # (possibly slow) 4K capture we cannot annotate.
        if [ "$grid" -gt 0 ] || [ -n "$mark" ]; then
            [ -n "$IM_MODE" ] || die "--grid/--mark/--cursor draw overlays and need ImageMagick (import/identify, or magick); the rest of shot works without it"
        fi

        [ "$delay" -gt 0 ] && sleep "$delay"
        mkdir -p "$(dirname "$out")"
        if [ -z "$IM_MODE" ]; then
            if [ "$HAS_FFMPEG" -eq 0 ]; then
                {
                    echo "ERROR: no capture backend (exit 2)"
                    install_hint imagemagick ffmpeg
                    echo "  then: $SELF check"
                } >&2
                exit 2
            fi
            [ "${XCTRL_NO_FFMPEG:-0}" != "1" ] \
                || die "ImageMagick is missing and XCTRL_NO_FFMPEG=1 disables the ffmpeg fallback; unset it or install imagemagick"
        fi
        is_jpeg=0
        case "$out" in *.jpg|*.jpeg|*.JPG|*.JPEG) is_jpeg=1 ;; esac
        # Accepts the ImageMagick shape used below and mirrors it with ffmpeg
        # when `import` is unavailable: `-window root [-crop WxH+X+Y]` and
        # `-window <id>`.
        capture() {
            if [ -n "$IM_MODE" ]; then
                if [ "$is_jpeg" -eq 1 ]; then
                    im_import "$@" -quality "$quality" "$out"
                else
                    im_import "$@" "$out"
                fi
                return
            fi
            case "${2:-}" in
                root)
                    if [ "${3:-}" = "-crop" ] && [ -n "${4:-}" ]; then
                        if [[ "$4" =~ ^([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)$ ]]; then
                            ffmpeg_capture "$out" "$is_jpeg" "$dual" "$dualw" "$quality" \
                                "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" \
                                "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$maxw"
                        else
                            echo "ERROR: crop geometry must be WxH+X+Y (got '$4')" >&2
                            return 1
                        fi
                    else
                        ffmpeg_capture "$out" "$is_jpeg" "$dual" "$dualw" "$quality" "" "" "" "" "$maxw"
                    fi
                    ;;
                ''|*[!0-9]*)
                    echo "ERROR: ffmpeg capture only supports root, root+crop or a numeric window id" >&2
                    return 1
                    ;;
                *)
                    # x11grab addresses a single window directly
                    if [ "$is_jpeg" -eq 1 ]; then
                        timeout 20 ffmpeg -loglevel error -nostdin -y -f x11grab \
                            -window_id "$2" -draw_mouse 0 -i "$DISPLAY" -frames:v 1 \
                            -c:v mjpeg -q:v "$(( 31 - quality * 30 / 100 ))" "$out" 2>/dev/null
                    else
                        timeout 20 ffmpeg -loglevel error -nostdin -y -f x11grab \
                            -window_id "$2" -draw_mouse 0 -i "$DISPLAY" -frames:v 1 \
                            "$out" 2>/dev/null
                    fi
                    ;;
            esac
        }

        capture_ok=0; view_first=0
        # Resolve the default view path before capturing: the ffmpeg fast path
        # emits the native frame and the preview from a single grab. A region
        # no wider than the view is already cheap to read, so it becomes its
        # own "view" instead of paying for a duplicate file.
        if [ -z "$dual" ] && [ "$noview" -eq 0 ]; then
            dual_view_skip=0
            if [ -n "$crop" ] && [ -z "$win_id" ]; then
                cw=${crop%%x*}
                if is_uint "${cw:-}" && [ "$cw" -le "$dualw" ]; then dual_view_skip=1; fi
            fi
            if [ "$dual_view_skip" -eq 1 ]; then
                dual="$out"; view_first=1
            else
                case "$out" in
                    *.*) dual="${out%.*}.view.jpg" ;;
                    *)   dual="${out}.view.jpg" ;;
                esac
            fi
        fi
        if [ -z "$win_id" ] && [ -z "$crop" ] \
                && [ "${XCTRL_NO_FFMPEG:-0}" != "1" ] && ff_usable; then
            if ffmpeg_capture "$out" "$is_jpeg" "$dual" "$dualw" "$quality" "" "" "" "" "$maxw"; then
                capture_ok=1
                [ -z "$dual" ] || view_first=1
            else
                if [ -n "$IM_MODE" ]; then
                    echo "WARN: ffmpeg grab failed, falling back to ImageMagick import" >&2
                else
                    echo "WARN: ffmpeg grab failed; retrying once before giving up" >&2
                fi
                rm -f "$out" 2>/dev/null || true
                [ -z "$dual" ] || rm -f "$dual" 2>/dev/null || true
            fi
        fi

        if [ "$capture_ok" -eq 0 ]; then
            if [ -n "$win_id" ]; then
                wid=$(resolve_win_id "$win_id")
                [ -n "$wid" ] || { echo "ERROR: no window matched '$win_id'" >&2; exit 4; }
                wgeo=$(xdotool getwindowgeometry --shell "$wid" 2>/dev/null || true)
                gx=$(printf '%s\n' "$wgeo" | awk -F= '/^X=/{print $2}')
                gy=$(printf '%s\n' "$wgeo" | awk -F= '/^Y=/{print $2}')
                gwd=$(printf '%s\n' "$wgeo" | awk -F= '/^WIDTH=/{print $2}')
                ght=$(printf '%s\n' "$wgeo" | awk -F= '/^HEIGHT=/{print $2}')
                win_done=0
                if is_uint "${gx:-}" && is_uint "${gy:-}" && is_uint "${gwd:-}" && is_uint "${ght:-}" \
                        && [ "$gwd" -gt 40 ] && [ "$ght" -gt 40 ] \
                        && [ "${XCTRL_NO_FFMPEG:-0}" != "1" ] && ff_usable; then
                    # Grabbing the window rectangle is ~3x faster than
                    # `import -window`, at the cost of seeing through occluders.
                    if ffmpeg_capture "$out" "$is_jpeg" "$dual" "$dualw" "$quality" \
                            "$gx" "$gy" "$gwd" "$ght" "$maxw"; then
                        win_done=1
                        [ -z "$dual" ] || view_first=1
                        echo "note: window grabbed as a screen rectangle (occluded parts show through)" >&2
                    fi
                fi
                if [ "$win_done" -eq 0 ] && ! capture -window "$wid"; then
                    # Per-window capture is unreliable on 4K/composited setups;
                    # fall back to grabbing the window rectangle off the root.
                    if is_uint "${gx:-}" && is_uint "${gy:-}" && is_uint "${gwd:-}" && is_uint "${ght:-}"; then
                        echo "WARN: per-window capture failed; grabbed the window rectangle off the screen instead (occluded parts show through)" >&2
                        capture -window root -crop "${gwd}x${ght}+${gx}+${gy}" \
                            || die "window capture failed (4K screens: use --crop instead)"
                    else
                        die "window capture failed (4K screens: use --crop instead)"
                    fi
                fi
            elif [ -n "$crop" ]; then
                # root capture + crop: reliable on 4K/multi-monitor where
                # per-window capture may fail
                capture -window root -crop "$crop" || die "cropped capture failed"
            else
                # A busy X server occasionally hands back an empty frame; one
                # short retry covers it without masking a real failure.
                if ! capture -window root; then
                    sleep 0.25
                    capture -window root || die "screen capture failed"
                fi
            fi
        fi
        [ -s "$out" ] || die "capture produced no data: $out"

        orig=$(img_size "$out")
        [ -n "$orig" ] || die "cannot read image size: $out"

        final="$orig"
        if [ "$maxw" -gt 0 ] && [ "${orig%x*}" -gt "$maxw" ]; then
            tmp="${out}.tmp.$$"
            if [ -n "$IM_MODE" ]; then
                case "$out" in
                    *.jpg|*.jpeg|*.JPG|*.JPEG)
                        im_convert "$out" -resize "${maxw}x>" -quality "$quality" "$tmp" || { rm -f "$tmp"; die "downscale failed"; } ;;
                    *)
                        im_convert "$out" -resize "${maxw}x>" "$tmp" || { rm -f "$tmp"; die "downscale failed"; } ;;
                esac
            else
                ff_resize "$out" "$tmp" "$maxw" "$is_jpeg" "$quality" || { rm -f "$tmp"; die "downscale failed"; }
            fi
            mv -f "$tmp" "$out" || die "cannot replace $out"
            final=$(img_size "$out")
            [ -n "$final" ] || die "cannot read image size: $out"
        fi

        fw=${final%x*}; fh=${final#*x}
        off_x=0; off_y=0

        if [ -n "$crop" ]; then
            base_w=${crop%%x*}
            ox=""; oy=""
            if [[ "$crop" =~ ^[0-9]+x[0-9]+([+-][0-9]+)([+-][0-9]+)$ ]]; then
                ox=${BASH_REMATCH[1]}; oy=${BASH_REMATCH[2]}
                off_x=${ox#+}; off_y=${oy#+}
            fi
            if is_uint "$base_w" && [ "$fw" -gt 0 ]; then
                scale=$(awk -v b="$base_w" -v i="$fw" 'BEGIN { printf "%.3f", b/i }')
            else
                scale="1.000"
            fi
            echo "saved: $out"
            echo "image: $final  crop: $crop  scale: $scale"
            if [ -n "$ox" ]; then
                echo "crop offset: ${ox}${oy}  (screen = offset + image_coord * scale)"
            fi
        elif [ -n "$win_id" ]; then
            base_w=${orig%x*}
            if is_uint "$base_w" && [ "$fw" -gt 0 ]; then
                scale=$(awk -v b="$base_w" -v i="$fw" 'BEGIN { printf "%.3f", b/i }')
            else
                scale="1.000"
            fi
            # Window captures are relative to the window; record the window
            # origin so coord/click --view can return screen coords directly.
            winpos=$(xdotool getwindowgeometry --shell "$wid" 2>/dev/null || true)
            wox=$(printf '%s\n' "$winpos" | awk -F= '/^X=/{print $2}')
            woy=$(printf '%s\n' "$winpos" | awk -F= '/^Y=/{print $2}')
            if is_uint "${wox:-}" && is_uint "${woy:-}" 2>/dev/null; then
                off_x=$wox; off_y=$woy
            fi
            echo "saved: $out"
            echo "image: $final  window: $wid  scale: $scale (coords relative to window)"
            [ "$off_x" = "0" ] && [ "$off_y" = "0" ] || echo "window origin: +${off_x}+${off_y}  (coord/click --view add it automatically)"
        else
            sg=$(screen_geometry)
            sw=${sg%x*}; shgt=${sg#*x}
            if [ -n "$sw" ] && [ "$fw" -gt 0 ]; then
                scale=$(awk -v s="$sw" -v i="$fw" 'BEGIN { printf "%.3f", s/i }')
            else
                scale="1.000"
            fi
            echo "saved: $out"
            echo "image: $final  screen: ${sw:-?}x${shgt:-?}  scale: $scale"
        fi

        if [ -n "$since" ]; then
            [ -s "$since" ] || die "--since baseline not found: $since"
            bsize=$(img_size "$since")
            if [ "$bsize" != "$final" ]; then
                echo "WARN: --since baseline is $bsize but capture is $final; keeping full image" >&2
                echo "delta: skipped (size mismatch)"
            else
                bbox=$(im_convert "$since" "$out" -compose difference -composite \
                       -colorspace Gray -threshold 10% -format '%@' info: 2>/dev/null || true)
                if [[ "$bbox" =~ ^([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)$ ]] \
                   && [ "${BASH_REMATCH[1]}" -gt 0 ] && [ "${BASH_REMATCH[2]}" -gt 0 ]; then
                    dw=${BASH_REMATCH[1]}; dh=${BASH_REMATCH[2]}
                    dx=${BASH_REMATCH[3]}; dy=${BASH_REMATCH[4]}
                    pad=24
                    nx=$(( dx - pad )); [ "$nx" -lt 0 ] && nx=0
                    ny=$(( dy - pad )); [ "$ny" -lt 0 ] && ny=0
                    nw=$(( dw + dx - nx + pad )); [ "$nw" -gt $(( fw - nx )) ] && nw=$(( fw - nx ))
                    nh=$(( dh + dy - ny + pad )); [ "$nh" -gt $(( fh - ny )) ] && nh=$(( fh - ny ))
                    dtmp="${out}.delta.$$"
                    # +repage first: --crop captures carry a page offset, which
                    # would otherwise shift the delta crop off-canvas
                    im_convert "$out" +repage -crop "${nw}x${nh}+${nx}+${ny}" +repage "$dtmp" \
                        || { rm -f "$dtmp"; die "delta crop failed"; }
                    mv -f "$dtmp" "$out" || die "cannot replace $out"
                    echo "delta: ${nw}x${nh}+${nx}+${ny}  (delta-local coords: screen = origin above + (delta_offset + image_coord) * scale)"
                else
                    echo "delta: none (identical to $since)"
                fi
            fi
        fi

        # A cheap downscaled preview is produced by default: on a 4K screen a
        # native PNG costs 3-4x the vision tokens of a 1280px view. When the
        # ffmpeg path ran, the preview already came out of the same grab.
        dscale=""
        if [ -n "$dual" ]; then
            if [ "$view_first" -eq 0 ]; then
                mkdir -p "$(dirname "$dual")" 2>/dev/null || true
                dtmp="${dual}.tmp.$$"
                d_jpeg=0
                case "$dual" in *.jpg|*.jpeg|*.JPG|*.JPEG) d_jpeg=1 ;; esac
                if [ -n "$IM_MODE" ]; then
                    if [ "$d_jpeg" -eq 1 ]; then
                        im_convert "$out" -resize "${dualw}x>" -quality "$quality" "$dtmp" || { rm -f "$dtmp"; die "view preview failed"; }
                    else
                        im_convert "$out" -resize "${dualw}x>" "$dtmp" || { rm -f "$dtmp"; die "view preview failed"; }
                    fi
                else
                    ff_resize "$out" "$dtmp" "$dualw" "$d_jpeg" "$quality" || { rm -f "$dtmp"; die "view preview failed"; }
                fi
                mv -f "$dtmp" "$dual" || die "cannot replace $dual"
            fi
            dfinal=$(img_size "$dual")
            dfw=${dfinal%x*}
            # view-scale maps view-image coords to SCREEN coords (not main-image coords)
            if [ -n "$crop" ]; then
                bw=${crop%%x*}
            elif [ -n "$win_id" ]; then
                bw=${orig%x*}
            else
                sg=$(screen_geometry); bw=${sg%x*}
            fi
            if [ -n "$bw" ] && [ "$dfw" -gt 0 ]; then
                dscale=$(awk -v w="$bw" -v i="$dfw" 'BEGIN { printf "%.3f", w / i }')
            else
                dscale="1.000"
            fi
            echo "view: $dual  image: $dfinal  view-scale: $dscale"
        fi
        # Annotations go on the image the caller actually reads. Drawing on the
        # 4K original costs ~600ms (PNG decode + re-encode); the 1280px view is
        # the same picture at ~40ms, and the overlay lands where the eye is.
        ann_img="$out"; ann_jpeg="$is_jpeg"; ann_scale="$scale"
        ann_ox="$off_x"; ann_oy="$off_y"
        ann_w="$fw"; ann_h="$fh"; ann_size="$final"
        if [ -n "$dual" ] && [ -f "$dual" ]; then
            ann_dims=$(img_size "$dual")
            if [ -n "$ann_dims" ]; then
                ann_img="$dual"; ann_w=${ann_dims%x*}; ann_h=${ann_dims#*x}
                ann_scale="$dscale"; ann_size="$dfinal"
                case "$dual" in
                    *.jpg|*.jpeg|*.JPG|*.JPEG) ann_jpeg=1 ;;
                    *)                         ann_jpeg=0 ;;
                esac
            fi
        fi

        if [ "$grid" -gt 0 ]; then
            # coarsen the step until the grid stays readable (<= ~80 lines total)
            while :; do
                nv=$(awk -v f="$ann_w" -v s="$ann_scale" -v g="$grid" 'BEGIN { printf "%d", int(f * s / g) + 1 }')
                nh=$(awk -v f="$ann_h" -v s="$ann_scale" -v g="$grid" 'BEGIN { printf "%d", int(f * s / g) + 1 }')
                [ $(( nv + nh )) -le 80 ] && break
                grid=$(( grid * 2 ))
            done
            lines=$(awk -v fw="$ann_w" -v fh="$ann_h" -v ox="$ann_ox" -v oy="$ann_oy" \
                         -v g="$grid" -v s="$ann_scale" 'BEGIN {
                step = g / s;
                for (i = 0; ; i++) {
                    ix = i * step; if (ix > fw) break;
                    printf "V %.0f %d\n", ix, ox + ix * s;
                }
                for (i = 0; ; i++) {
                    iy = i * step; if (iy > fh) break;
                    printf "H %.0f %d\n", iy, oy + iy * s;
                }
            }')
            gargs=(-stroke 'rgba(0,229,255,0.55)' -strokewidth 1 -fill none)
            while read -r kind a b; do
                [ -n "$kind" ] || continue
                if [ "$kind" = "V" ]; then
                    gargs+=(-draw "line $a,0 $a,$ann_h")
                else
                    gargs+=(-draw "line 0,$a $ann_w,$a")
                fi
            done <<< "$lines"
            gargs+=(-fill 'rgba(0,229,255,0.95)' -undercolor 'rgba(0,0,0,0.55)' -pointsize 13)
            while read -r kind a b; do
                [ -n "$kind" ] || continue
                if [ "$kind" = "V" ]; then
                    gargs+=(-annotate "+$(( a + 3 ))+15" "$b")
                else
                    gargs+=(-annotate "+2+$(( a + 14 ))" "$b")
                fi
            done <<< "$lines"
            gtmp="${ann_img}.grid.$$"
            # +repage first: cropped captures keep virtual-page geometry
            # (+X+Y offset), and -annotate positions relative to the PAGE,
            # not the image — labels would land outside the canvas otherwise.
            if [ "$ann_jpeg" -eq 1 ]; then
                im_convert "$ann_img" +repage "${gargs[@]}" -quality "$quality" "$gtmp" || { rm -f "$gtmp"; die "grid draw failed"; }
            else
                im_convert "$ann_img" +repage "${gargs[@]}" "$gtmp" || { rm -f "$gtmp"; die "grid draw failed"; }
            fi
            mv -f "$gtmp" "$ann_img" || die "cannot replace $ann_img"
            echo "grid: step ${grid}px (labels are screen coords; drawn on $(basename "$ann_img"))"
        fi

        if [ -n "$mark" ]; then
            mx=${mark%,*}; my=${mark#*,}
            ix=$(awk -v x="$mx" -v o="$ann_ox" -v s="$ann_scale" 'BEGIN { printf "%.0f", (x-o)/s }')
            iy=$(awk -v y="$my" -v o="$ann_oy" -v s="$ann_scale" 'BEGIN { printf "%.0f", (y-o)/s }')
            if [ "$ix" -lt 0 ] || [ "$iy" -lt 0 ] || [ "$ix" -ge "$ann_w" ] || [ "$iy" -ge "$ann_h" ]; then
                die "--mark ($mx,$my) is outside the captured image (${ann_size})"
            fi
            mr=$(( ann_w / 40 )); [ "$mr" -lt 8 ] && mr=8
            mtmp="${ann_img}.mark.$$"
            if [ "$ann_jpeg" -eq 1 ]; then
                im_convert "$ann_img" -stroke '#ff2222' -strokewidth 2 -fill none \
                    -draw "line $((ix-mr)),$iy $((ix+mr)),$iy line $ix,$((iy-mr)) $ix,$((iy+mr)) circle $ix,$iy $((ix+mr/3)),$iy" \
                    -quality "$quality" "$mtmp" || { rm -f "$mtmp"; die "cannot draw mark"; }
            else
                im_convert "$ann_img" -stroke '#ff2222' -strokewidth 2 -fill none \
                    -draw "line $((ix-mr)),$iy $((ix+mr)),$iy line $ix,$((iy-mr)) $ix,$((iy+mr)) circle $ix,$iy $((ix+mr/3)),$iy" \
                    "$mtmp" || { rm -f "$mtmp"; die "cannot draw mark"; }
            fi
            mv -f "$mtmp" "$ann_img" || die "cannot replace $ann_img"
            echo "mark: screen ($mx,$my) -> image ($ix,$iy) on $(basename "$ann_img")"
        fi

        if [ -z "$since" ]; then
            shot_id="${START_MS}-$$-${RANDOM}"
            shot_screen=$(screen_geometry)
            shot_source="$shot_screen"; shot_geom=""; shot_window=""
            if [ -n "$win_id" ]; then
                shot_window="$wid"; shot_geom="$wgeo"; shot_source="${gwd}x${ght}"
                # Use the capture-time origin and invalidate a window that moved during the grab.
                if [ -z "$wgeo" ] || [ "$wgeo" != "$winpos" ] || ! is_uint "$gx" || ! is_uint "$gy"; then shot_source=""; fi
            elif [ -n "$crop" ]; then
                shot_source="${crop%%[+-]*}"
                # ImageMagick may clip or reinterpret a crop at screen edges.
                if ! [[ "$crop" =~ ^([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)$ ]] \
                    || ! awk -v w="${shot_source%x*}" -v h="${shot_source#*x}" -v x="$off_x" -v y="$off_y" \
                        -v sw="${shot_screen%x*}" -v sh="${shot_screen#*x}" 'BEGIN {exit !(x+w<=sw && y+h<=sh)}'; then shot_source=""; fi
            fi
            if state_write "$out" "$scale" "$off_x" "$off_y" "$dual" "${dscale:-$scale}" \
                "$shot_id" "${dfinal:-$final}" "$shot_source" "$shot_screen" "$shot_window" "$shot_geom"; then
                [ -z "$shot_source" ] || echo "shot-id: $shot_id"
            else
                echo "WARN: could not save screenshot state" >&2
            fi
        else
            echo "note: --since shot does not update --view state (delta coords need the delta offset above)"
        fi

        if [ -n "$dual" ]; then
            if [ "$dual" = "$out" ]; then
                echo "open: $out  (region is already ≤${dualw}px wide; this image IS the view — click --view <x> <y> works on it)"
            else
                echo "open: $dual  (vision input: read this one; click --view <x> <y> takes its coords directly)"
            fi
        fi
        if awk -v s="$scale" 'BEGIN { exit !(s > 1.001) }'; then
            echo "hint: native coords need *scale; prefer click --view <x> <y> on the view image, or $0 coord --view <x> <y>"
        fi
        ;;

    zoom)
        [ "$#" -eq 4 ] && [[ "$1" = *.png && "$2" = --shot-id ]] \
            || die "usage: zoom <out.png> --shot-id <id> <WxH+X+Y> (coordinates in the last preview)"
        out="$1"; source_id="$3"; region="$4"
        [[ "$out" = /* ]] || out="./$out"
        if ! [[ "$region" =~ ^([1-9][0-9]{0,8})x([1-9][0-9]{0,8})\+([0-9]{1,9})\+([0-9]{1,9})$ ]]; then
            die "zoom: region must be WxH+X+Y with non-negative offsets"
        fi
        zw=${BASH_REMATCH[1]}; zh=${BASH_REMATCH[2]}; zx=${BASH_REMATCH[3]}; zy=${BASH_REMATCH[4]}
        [ -f "$STATE_FILE" ] || die "zoom: no previous shot; take a fresh shot"
        state_load
        shot_age=$(( $(date +%s) - ${XCTRL_TS:-0} ))
        [ -n "$source_id" ] && [ "$source_id" = "${XCTRL_SHOT_ID:-}" ] \
            && [ "$shot_age" -ge 0 ] && [ "$shot_age" -le 300 ] && [ -s "${XCTRL_VIEW:-$XCTRL_OUT}" ] \
            || die "zoom: screenshot is stale, missing or replaced; take a fresh shot"
        [[ "${XCTRL_IMAGE_SIZE:-}" =~ ^[1-9][0-9]*x[1-9][0-9]*$ && "${XCTRL_SOURCE_SIZE:-}" =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]] \
            || die "zoom: screenshot geometry unavailable"
        main="$XCTRL_OUT"; [[ "$main" = /* ]] || main="./$main"
        [ -s "$main" ] && [ "$(img_size "$main")" = "$XCTRL_SOURCE_SIZE" ] \
            || die "zoom: saved main image is not native size; take a shot without --max-width"
        # Floor the near edges and ceil the far edges so the whole view region is included.
        read -r zx zy zw zh < <(awk -v x="$zx" -v y="$zy" -v w="$zw" -v h="$zh" \
            -v iw="${XCTRL_IMAGE_SIZE%x*}" -v ih="${XCTRL_IMAGE_SIZE#*x}" \
            -v sw="${XCTRL_SOURCE_SIZE%x*}" -v sh="${XCTRL_SOURCE_SIZE#*x}" '
            BEGIN {
                if (x+w>iw || y+h>ih) exit 1
                left=int(x*sw/iw); top=int(y*sh/ih)
                right=int(((x+w)*sw+iw-1)/iw); bottom=int(((y+h)*sh+ih-1)/ih)
                printf "%d %d %d %d\n", left, top, right-left, bottom-top
            }') || die "zoom: region is outside the screenshot"
        [ ! -e "$out" ] && [ ! -L "$out" ] || die "zoom: output already exists; choose a new path"
        need_tool timeout
        temp_zoom=$(mktemp -d -- "$(dirname -- "$out")/.xctrl-zoom.XXXXXX") || die "zoom: cannot create temporary output"
        if [ -n "$IM_MODE" ]; then
            convert_cmd=convert; [ "$IM_MODE" != im7 ] || convert_cmd=magick
            timeout 20 "$convert_cmd" "$main" +repage -crop "${zw}x${zh}+${zx}+${zy}" +repage "$temp_zoom/crop.png"
        else
            timeout 20 ffmpeg -loglevel error -nostdin -i "$main" \
                -vf "crop=${zw}:${zh}:${zx}:${zy}:exact=1" -frames:v 1 -threads 1 "$temp_zoom/crop.png"
        fi
        crop_rc=$?
        if [ "$crop_rc" -ne 0 ] || [ "$(img_size "$temp_zoom/crop.png")" != "${zw}x${zh}" ] \
                || ! ln -T -- "$temp_zoom/crop.png" "$out"; then
            rm -rf -- "$temp_zoom"
            die "zoom: could not save crop"
        fi
        rm -rf -- "$temp_zoom"
        zoom_id="${START_MS}-$$-${RANDOM}"
        state_write "$out" 1.000 "$(( XCTRL_OFF_X + zx ))" "$(( XCTRL_OFF_Y + zy ))" "$out" 1.000 \
            "$zoom_id" "${zw}x${zh}" "${zw}x${zh}" "$XCTRL_SCREEN_SIZE" "${XCTRL_SHOT_WINDOW:-}" \
            "${XCTRL_WINDOW_GEOM:-}" "$XCTRL_TS" || die "zoom: crop saved but could not bind its coordinates"
        printf 'open: %s\nimage: %sx%s\nshot-id: %s\n' "$out" "$zw" "$zh" "$zoom_id"
        ;;

    coord)
        if [ "${1:-}" = "--view" ] || [ "${1:-}" = "--last" ]; then
            shift
            [ $# -ge 2 ] || die "usage: coord --view <x> <y>   (coords measured on the last shot's view image)"
            [ -f "$STATE_FILE" ] || die "--view: no previous shot recorded (run shot first)"
            state_load
            awk -v x="$1" -v y="$2" -v s="$XCTRL_VIEW_SCALE" -v ox="$XCTRL_OFF_X" -v oy="$XCTRL_OFF_Y" \
                'BEGIN { printf "%d %d\n", ox + x*s, oy + y*s }'
            exit 0
        fi
        [ $# -ge 3 ] || die "usage: coord <img_x> <img_y> <scale> [offset_x offset_y]"
        awk -v x="$1" -v y="$2" -v s="$3" -v ox="${4:-0}" -v oy="${5:-0}" \
            'BEGIN { printf "%d %d\n", ox + x*s, oy + y*s }'
        ;;

    state)
        state_load
        if [ ! -f "$STATE_FILE" ]; then
            echo "no shot recorded yet ($STATE_FILE)"
            exit 0
        fi
        echo "state: $STATE_FILE"
        echo "shot : ${XCTRL_OUT:-?}"
        echo "view : ${XCTRL_VIEW:-none}"
        echo "scale: ${XCTRL_SCALE}  view-scale: ${XCTRL_VIEW_SCALE}  offset: +${XCTRL_OFF_X}+${XCTRL_OFF_Y}"
        echo "age  : $(( $(date +%s) - ${XCTRL_TS:-0} ))s"
        if [ -z "${XCTRL_VIEW:-}" ]; then
            echo "note : last shot had no view image (--no-view); --view falls back to native coords"
        elif [ ! -f "$XCTRL_VIEW" ]; then
            echo "stale: view image is gone — re-shoot before using --view"
        fi
        if [ -n "${XCTRL_OUT:-}" ] && [ ! -f "$XCTRL_OUT" ]; then
            echo "stale: main image is gone"
        fi
        ;;

    log)
        n=20
        if [ "${1:-}" = "path" ]; then echo "$JOURNAL"; exit 0; fi
        if [ "${1:-}" = "-n" ]; then n="${2:-20}"; shift 2 || true; fi
        if [ ! -f "$JOURNAL" ]; then
            echo "no journal yet ($JOURNAL)"
            exit 0
        fi
        tail -n "$n" "$JOURNAL"
        ;;

    *)
        echo "unknown command: $cmd (run with no args for help)" >&2
        exit 1
        ;;
esac
