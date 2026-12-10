# x11-computer-use

**English** | [简体中文](README.zh-CN.md)

An X11 desktop control skill that follows the [Agent Skills specification](https://agentskills.io). It uses `xdotool` for mouse and keyboard input, ImageMagick or ffmpeg for screenshots, and optionally AT-SPI to inspect the accessibility tree. It works with Claude Code, Codex, Cursor, OpenCode, and other agents that support `SKILL.md`.

For web content, the skill prefers optional host browser tools: locate an element, act on it, then verify the page state. Use screenshots for visual-only content. Switch to X11 for native dialogs or when browser tools remain unreliable after rechecking the page. See the [browser workflow](references/browser.md).

> **Desktop path: X11 only.** In a Wayland session, the X11 tools can capture and control only XWayland applications.
>
> **Mouse actions use your real pointer.** `move`, `click`, `dclick`, `rclick`, and `drag` move the system pointer, so you cannot use it normally while those actions are running. There is no separate background pointer. Keyboard input goes to the focused window.

## Features

- **Bash core, no compilation:** Requires `xdotool` and one screenshot backend (ImageMagick or ffmpeg). Only the optional `ui` commands need system Python and AT-SPI.
- **Screenshots:** Capture the full screen, a window, a region, or just the changed area (`--since`). Other options include a default 1280 px preview (`<out>.view.jpg`), JPEG quality control, a coordinate grid (`--grid`), crosshair markers (`--mark`), and a pointer overlay (`--cursor`).
- **Fast capture:** When ffmpeg is available, `x11grab` can generate the native image and preview in one capture (0.40 s for a 4K full screen, compared with 0.93 s using the ImageMagick fallback).
- **Automatic coordinate conversion:** `shot` saves the capture geometry. `click --view` and `coord --view` convert preview coordinates to screen coordinates; `--dry-run` reports the result without moving the pointer.
- **Mouse:** Move, click, double-click, right-click, drag, and scroll using the real system pointer. Button numbers are supported.
- **Keyboard and clipboard:** Send shortcuts, enter text via clipboard paste by default to avoid input-method interference, and read or write the clipboard with `clipboard get/set`.
- **Action sequences:** Run multiple steps with `act`, including `click view <x> <y>` and observation steps such as `shot`, `waitfor`, and `ui`. Wait for a window or pixel change with `waitfor win/change`, verify a click by checking for a pixel change with `click --verify`, or shorten action delays with `XCTRL_FAST=1`.
- **Windows:** Search by title, list visible windows, activate a window, or query its geometry.
- **Concurrency and logging:** `flock` serializes input actions across agents without making read-only commands wait. `log` shows the JSONL action journal.
- **Optional semantic targeting:** `ui tree/find/click` use AT-SPI to locate controls by name. Use `--app`, `--win`, and `--roles` to reduce D-Bus calls and output. The skill refuses to click if Qt/DDE reports unreliable geometry.
- **Self-test:** `selftest.sh` runs 47 checks without moving the pointer, clicking, or pressing keys.

## Dependencies

- A Linux **X11** session. On Wayland, only XWayland windows are supported.
- [`xdotool`](https://github.com/jordansissel/xdotool).
- **At least one** screenshot backend:
  - ImageMagick 6 or 7: `import` and `identify`, plus `convert` for resizing and `--mark`. On ImageMagick 7, the script detects and uses `magick`. This backend supports all screenshot options.
  - [`ffmpeg`](https://ffmpeg.org) 4.4+ with `x11grab`: the fast path for full-screen capture (0.40 s versus 0.93 s with `import`). It can capture, resize, and compare regions without ImageMagick, but `--grid`, `--mark`, `--cursor`, and `--since` require ImageMagick.
- `xclip` or `xsel` for clipboard access and default paste-based `type`. If neither is installed, `type` warns and falls back to `xdotool type`.
- Optional: `fcitx5-remote` or `fcitx-remote` lets `type --no-clipboard` temporarily deactivate an active Fcitx input method and attempt to restore it afterward. This also applies when clipboard tools are missing.
- Optional: `ibus` and `setxkbmap` enable direct keystroke input with IBus. The script temporarily switches to the keyboard engine matching the current XKB layout and variant, then restores the original engine. Use `XCTRL_IBUS_DIRECT_ENGINE` to specify an installed `xkb:` engine.
- Optional: `at-spi2-core` and the `gi` bindings for system `/usr/bin/python3`. Only `ui tree/find/click` need them.

## Distribution compatibility

Most X11 distributions with `xdotool`, a screenshot backend, and coreutils should work. Packaging and desktop behavior may vary; there is no cross-distribution CI.

| Distribution | Install command | Status |
| :--- | :--- | :--- |
| Debian / Ubuntu / Deepin | `sudo apt install xdotool imagemagick xclip` (or `xdotool ffmpeg xclip`) | Both combinations tested on Deepin 25 X11 |
| Fedora | `sudo dnf install xdotool ImageMagick xclip` (or `xdotool ffmpeg xclip`) | Not tested |
| Arch / Manjaro | `sudo pacman -S xdotool imagemagick xclip` (or `xdotool ffmpeg xclip`) | Not tested; uses `magick` for ImageMagick 7 |
| openSUSE | `sudo zypper install xdotool ImageMagick xclip` (or `xdotool ffmpeg xclip`) | Not tested |

- **ImageMagick 6/7:** The script detects `import` and `identify` and falls back to `magick` subcommands when needed. On distributions that split ImageMagick into multiple packages, install the relevant subpackage if neither command is available.
- **ffmpeg-only setups:** `check` reports `ffmpeg fallback active`. Basic screenshots, `--verify`, and `waitfor` still work.
- **Window managers:** `win activate` tries EWMH first, then falls back to `windowfocus` and `windowraise`. Minimal window managers may still refuse focus.
- **Multiple monitors and negative coordinates:** `--crop` and `coord` accept negative offsets, but not all layouts have been tested.

After installing, run `./scripts/xctrl.sh check`. This read-only command reports `session / xdotool / imagemagick / ffmpeg / accessibility / screen` without moving the pointer. If dependencies are missing, it exits with code `2` and prints an install command for the local package manager (for example, `fix: sudo apt install xdotool`).

## Installation

**Option 1: skills CLI**

```bash
npx skills add ja-plus/x11-computer-use --skill x11-computer-use -g
```

**Option 2: clone manually**

```bash
git clone https://github.com/ja-plus/x11-computer-use ~/.claude/skills/x11-computer-use
```

For other agents, clone into their skills directory. The directory **must be named `x11-computer-use`** to match the `name` in [SKILL.md](SKILL.md). For a project-level Claude Code install, use `.claude/skills/x11-computer-use`.

## Quick start

```bash
./scripts/xctrl.sh check                # Check the environment
./scripts/xctrl.sh shot /tmp/screen.png  # Capture the screen and write screen.view.jpg
./scripts/xctrl.sh click --view 640 400  # Click using preview coordinates
./scripts/xctrl.sh shot /tmp/g.png --grid 200  # Add a coordinate grid
./scripts/xctrl.sh shot /tmp/c.png --cursor    # Mark the current pointer position
./scripts/xctrl.sh click 100 200         # Left-click at screen coordinates
./scripts/xctrl.sh scroll 960 540 3      # Scroll down three notches
./scripts/xctrl.sh key ctrl+c            # Send a keyboard shortcut
./scripts/xctrl.sh type "hello 世界"      # Paste text by default
./scripts/xctrl.sh act "click view 320 240 ; sleep 0.3 ; key Return"
./scripts/xctrl.sh act "click view 320 240 ; waitfor change 960 540 ; shot /tmp/a.png"
./scripts/xctrl.sh shot /tmp/b.png --win 12345 --since /tmp/a.png  # Capture only the changed region
./scripts/xctrl.sh ui find "Open" --win 12345 --roles "button,entry"  # Filter by window and role (optional)
./scripts/xctrl.sh win search "File Manager"  # Find a window by title
./scripts/xctrl.sh log -n 10             # Show the latest action log entries
```

## When to use this skill instead of built-in computer use

Many GUI agents ship a built-in computer-use tool with a fixed-size screenshot canvas and a small set of actions. It is a good default for inspecting the screen, clicking, and typing. Use this skill for more specific tasks:

| Task | Use |
| :--- | :--- |
| Basic clicking, typing, or scrolling | The agent's built-in computer-use tool |
| Capture a single window or region | `shot --win` or `shot --crop` |
| Locate a control by name | `ui find` |
| Read text copied from the UI | `clipboard get` |
| Wait for a pixel to change or a window to appear | `waitfor` |
| Paste Chinese or other text into an input field | `type` |
| Double-check coordinates before clicking | `shot --mark`, `shot --grid`, or `click --dry-run` |
| Inspect only the area that changed on each iteration | `shot --since` |

Use the default preview together with `click --view` to keep image token costs comparable to the built-in tool.

## Screenshots and coordinates

By default, `shot` captures at native resolution, writes a 1280 px-wide preview (`<out>.view.jpg`), and saves the capture geometry in its state file:

```text
$ ./scripts/xctrl.sh shot /tmp/s.png
saved: /tmp/s.png
image: 3840x2160  screen: 3840x2160  scale: 1.000
view: /tmp/s.view.jpg  image: 1280x720  view-scale: 3.000
open: /tmp/s.view.jpg  (vision input: read this one; click --view <x> <y> takes its coords directly)

$ ./scripts/xctrl.sh click --view 640 400 --dry-run
view (640,400) @3.000 -> screen (1920,1200)
dry-run: would click (1920,1200) button 1 — nothing moved, nothing clicked
```

On a 4K screen, the native PNG uses roughly three to four times as many image tokens as the preview. Open the preview for visual inspection. Use `--no-view` to disable it or `--max-width` to set the width of the main image.

For manual conversion, use `coord <x> <y> <scale> [off_x off_y]`. `coord --view` automatically adds the saved offset from `--crop` or `--win` and returns screen coordinates.

For clicks based on a screenshot, bind the click to the `shot-id` returned by `shot`. Take coordinates from the image shown after `open:` (or the main image when using `--no-view`):

```bash
./scripts/xctrl.sh shot /tmp/settings.png --win 12345
./scripts/xctrl.sh click --shot-id "$SHOT_ID" 240 160 --expect-win '^Settings$' --timeout 2
```

Replace `SHOT_ID` with the ID returned by the preceding command. A new screenshot replaces the coordinate state and invalidates the previous ID. Bound clicks check image coordinates, screen dimensions, and whether the `--win` target has moved, resized, or become obscured. Full-screen and cropped shots are not bound to a window. `--dry-run` checks coordinates and geometry without moving the pointer or checking for occlusion.

`--expect-win` waits for a new visible window, and `--expect-win-gone` waits for an existing matching window to disappear. Both match titles using a regular expression and return as soon as the condition is met, with a default timeout of 3 seconds. A timeout means **the click was sent, but the outcome is unconfirmed**; do not retry blindly. `--verify` only checks nearby pixel changes against a baseline taken after pointer movement and before the click. It does not prove the intended operation succeeded.

For automation, add `--json` to `click`. Stdout contains one JSON object; diagnostics go to stderr. For example, if a click was sent but the expected window did not appear:

```json
{"ok":false,"code":"EXPECT_TIMEOUT","action_sent":true,"verified":false,"verification":"window","exit_code":1}
```

`action_sent` is `false` if dispatch was not attempted, `true` if `xdotool` reported success, and `null` if delivery is unknown. `verified` is `null` if no check ran or the check was inconclusive. `ok` reflects the command's exit status, not the app's outcome. Re-observe before retrying when delivery is true or unknown.

### Observe and zoom

```bash
./scripts/xctrl.sh observe --win 12345 /tmp/settings.png
./scripts/xctrl.sh ui click "Save" --win 12345 --roles "push button" --exact --unique
./scripts/xctrl.sh zoom /tmp/detail.png --shot-id "$SHOT_ID" 160x100+320+200
```

`observe` combines a window screenshot and a compact AT-SPI control list without changing focus. It reports the screenshot and tree separately and can return either one if the other is unavailable. `--exact` matches the whole control name without regard to case. `--unique` refuses ambiguous matches; prefer a numeric window ID and the appropriate role to narrow the search.

`zoom` crops the saved native-size image without capturing again. Specify `WxH+X+Y` in the coordinates of `open:` (or the main image when there is no preview), use a new `.png` path, and use the returned `shot-id` with the crop's local coordinates. It inherits the original window binding and expiry, and replaces the previous ID. A scaled-down main image (for example, from `--max-width`) cannot be used as a native source.

If a target is ambiguous, draw a red crosshair before clicking:

```bash
./scripts/xctrl.sh shot /tmp/check.png --mark 1600,900
```

The center of the crosshair shows where `click 1600 900` would land.

### Window and incremental screenshots

`--win` captures only a window's client area, usually producing a much smaller image than a full-screen capture. Direct window capture can include obscured parts on composited desktops. If `import -window` fails, as it can on 4K displays, the script falls back to capturing the window's rectangle on the screen; overlapping windows will then be visible. Preview coordinates are relative to the window, and `--view` automatically adds its origin during conversion.

Use `--since` to keep only the region that changed since the baseline screenshot. If nothing changed, the command reports `delta: none`:

```bash
./scripts/xctrl.sh shot /tmp/b.png --win 12345 --since /tmp/a.png  # delta: none or delta: WxH+X+Y
```

Use the same capture settings and dimensions for the baseline and the new image; otherwise the script warns and keeps the full image. To convert coordinates from the cropped result, add the offsets from `delta:` before applying the capture scale and origin. `--since` requires ImageMagick, implies `--no-view`, leaves the `--view` state untouched, and cannot be combined with `--mark`, `--grid`, or `--cursor`.

For fast applications, set `XCTRL_FAST=1` to cut post-action delays from 0.2–0.5 s to 0.05 s. Use `waitfor` or `--verify` when the application may take longer to respond.

## Performance

Median timings over repeated runs at 4K (3840 × 2160):

| Operation | Time | Notes |
| :--- | :--- | :--- |
| `shot` (full screen and preview) | **~0.40 s** | ffmpeg produces both outputs from one capture |
| `shot --no-view` | ~0.32 s | |
| `shot --win` | ~0.53 s | Capturing the window rectangle is roughly three times as fast as `import -window` |
| `shot --grid` / `--mark` | ~0.50 s | Annotations are drawn on the preview; drawing on the 4K original takes ~0.95 s |
| `shot --crop 900x600` | ~0.30 s | Small regions use `import` to avoid ffmpeg startup overhead; images up to 1280 px wide can serve as their own preview |
| `shot --since` | ~0.40–0.58 s | Includes screenshot capture and cropping to the changed region |
| `move` / `click` | ~0.10 s | Includes locking and process startup |
| `pos` / `log` / `coord` | ~0.05 s | |

Without ffmpeg, a full-screen screenshot takes about 0.93 s (`import` and `convert` encode separately). A screenshot-then-click loop takes about 0.9 s on the script side, excluding model inference.

To reduce overhead, use `click --view` to avoid a separate coordinate conversion call, group actions and observations with `act`, use `--crop` for a specific region, or use `--since` to inspect only changed pixels.

## Repository layout

```text
x11-computer-use/
├── SKILL.md                  # Skill entry point (frontmatter and instructions)
├── scripts/
│   ├── xctrl.sh              # Core script
│   ├── uidump.py             # AT-SPI control tree for the ui subcommands
│   └── selftest.sh           # Non-destructive self-test
├── references/
│   └── troubleshooting.md    # Troubleshooting and known issues
├── README.md
├── README.zh-CN.md
└── LICENSE
```

## Self-test

```bash
./scripts/selftest.sh
```

The 47 checks cover prerequisites, screenshots, resizing, grids, previews and state, `click/coord --view`, pointer preservation during `--dry-run`, preview reuse for small captures, `act` coordinates and observation steps, `--since` and its size-mismatch fallback and state isolation, `waitfor` timeouts, clipboard access, read-only commands under the action lock, and `ui` fallback and filtering. The test does not move the pointer, click, or press keys. It temporarily reads and writes the clipboard and restores it afterward. State and journal files are kept in a temporary directory.

Run `python3 scripts/test_click.py` for mock-based click and JSON regression tests. For real X11 input, run `dbus-run-session -- /usr/bin/python3 scripts/test_x11.py` with Xvfb, ImageMagick, `xprop`, `xwininfo`, and GTK 3/AT-SPI bindings installed. The latter starts its own virtual display and checks event counts in GTK test windows. Neither test suite uses the real desktop.

## Safety guidelines

- Do not move the pointer, click, or capture the screen unless the user explicitly asks you to.
- Tell the user that mouse actions take over their real pointer, and get their consent before proceeding.
- Check a screenshot to confirm target coordinates before clicking. Use `--mark` to double-check uncertain positions.
- Ask for confirmation before actions such as deleting, sending, or making payments.
- Verify the result of each action with a screenshot.

## Known limitations

- Actions use coordinates by default. The optional `ui` commands require `at-spi2-core`. Qt/DDE applications often report 0×0 bounds or local coordinates; use the tree as a list of controls and locate the target in a screenshot instead.
- Native Wayland windows are not supported.
- `type` pastes into the focused window using `xclip` or `xsel` by default. Terminals usually need `--paste-key ctrl+shift+v`. See [Troubleshooting](references/troubleshooting.md).
- `import -window` can fail on 4K displays. The fallback captures the window rectangle on the screen, including any overlap from other windows.
- `--since` requires ImageMagick and a baseline with the same capture settings and dimensions.
- `ui --win` matches the AT-SPI frame name. GTK/Chrome names usually match the X11 title, but Qt/DDE may report an object name such as `DMainWindow`; use `--app` instead. For `--roles`, use the role names in the actual tree (for example, DDE reports `button`, not `push button`).

## License

[MIT](LICENSE)
