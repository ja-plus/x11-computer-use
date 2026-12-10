# x11-computer-use

[English](README.md) | **简体中文**

一个遵循 [Agent Skills 规范](https://agentskills.io) 的 X11 桌面控制 skill：用 `xdotool` 注入鼠标/键盘事件，用 ImageMagick `import` 截屏，可选通过 AT-SPI 读取语义控件树。适用于 Claude Code、Codex、Cursor、OpenCode 等支持 `SKILL.md` 的 agent。

操作网页时，本 skill 优先用宿主浏览器工具定位元素、执行操作并验证页面状态。纯视觉内容用截图；遇到原生弹窗，或重新定位后浏览器工具仍不可靠时，可主动切到 X11。见[浏览器工作流](references/browser.md)。

> **桌面路径仅支持 X11。** 在 Wayland 会话中，X11 工具只能操作和截取 XWayland 应用。
>
> **注意：鼠标操作会占用用户的真实鼠标/光标。** `move`、`click`、`dclick`、`rclick`、`drag` 会把系统指针移动到目标坐标，操作期间用户无法正常使用鼠标；本 skill 没有独立的“后台光标”。键盘输入同样会进入当前焦点窗口。

## 特性

- **核心零编译、纯 bash**：只依赖 `xdotool` + 一个截屏后端（ImageMagick **或** ffmpeg，二选一）；可选的 `ui` 语义命令才需要系统 Python + AT-SPI
- **截图**：全屏 / 指定窗口 / 区域裁剪 / 增量变化（`--since`）；默认附带 1280px 预览（`<out>.view.jpg`）、JPEG 质量控制、`--grid` 坐标网格、`--mark` 十字复核、`--cursor` 叠加指针
- **快照快**：检测到 ffmpeg 时走 x11grab，一次抓取同时产出原生图与 view（4K 全屏 0.40s，ImageMagick 回退 0.93s）
- **坐标免手算**：`shot` 记录几何到 state 文件，`click --view` / `coord --view` 直接把 view 图坐标换算成屏幕坐标；`--dry-run` 只换算不动鼠标
- **鼠标**：移动、单击、双击、右键、拖拽、滚轮（会占用用户的真实光标），支持按键编号
- **键盘 / 剪贴板**：组合键、文本输入（中英文默认粘贴，避免被输入法截获）、`clipboard get/set`
- **动作编排**：`act` 宏一次执行多步（宏内可直接写 `click view <x> <y>` 用 view 坐标，也支持 `shot`/`waitfor`/`ui` 感知步骤，一次往返完成「动作→等待→截图」）、`waitfor win/change` 条件等待、`click --verify` 点击像素验证、`XCTRL_FAST=1` 缩短动作间歇
- **窗口**：按标题搜索、列出可见窗口、激活、查询几何
- **并发与可观测**：`flock` 单飞（多个 agent 不会抢光标，只读命令不排队）+ JSONL 动作日志（`log`）
- **语义定位（可选）**：`ui tree/find/click` 走 AT-SPI，按控件名定位，`--app/--win/--roles` 限定遍历范围（省 DBus 往返与输出）；Qt/DDE 几何不可信时自动拒绝点击
- **自检**：`selftest.sh` 47 项，不移动鼠标、不点击、不按键

## 依赖

- Linux **X11** 会话（Wayland 下仅能操作 XWayland 窗口）
- [`xdotool`](https://github.com/jordansissel/xdotool)
- 截屏后端，**两者有其一即可**：
  - ImageMagick 6 或 7：`import`、`identify`（缩放与 `--mark` 需要 `convert`；IM7 用 `magick`，脚本自动识别）—— 功能最全
  - [`ffmpeg`](https://ffmpeg.org) 4.4+（x11grab）：既是快路径（全屏 0.40s vs `import` 0.93s），也是**没有 ImageMagick 时的完整兜底**（抓屏/缩放/区域比对都由它承担，只有 `--grid`/`--mark`/`--cursor` 不可用）
- `xclip` 或 `xsel`（剪贴板读写及 `type` 默认粘贴用；缺失时警告并退回 `xdotool type`）
- 可选：`fcitx5-remote` 或 `fcitx-remote`，用于 `type --no-clipboard`（含缺少剪贴板工具时的回退）临时停用已激活的 Fcitx 输入法，结束后尝试恢复
- 可选：`ibus` 和 `setxkbmap`，用于 IBus 逐键直输：临时切到与当前 XKB 布局和变体匹配的键盘引擎，再恢复原引擎；也可用 `XCTRL_IBUS_DIRECT_ENGINE` 指定已安装的 `xkb:` 引擎
- 可选：`at-spi2-core` + 系统 `/usr/bin/python3` 的 `gi` 绑定（仅 `ui tree/find/click` 需要；缺失时其余命令不受影响）

## 发行版兼容性

脚本只依赖 X11 标准协议、`xdotool`、截屏后端（ImageMagick 或 ffmpeg）和 coreutils，**有这些工具的 X11 发行版通常都能用**；但不同发行版存在差异，不能保证零调整（没有做跨发行版 CI）：

| 发行版 | 安装命令 | 状态 |
| :--- | :--- | :--- |
| Debian / Ubuntu / Deepin | `sudo apt install xdotool imagemagick xclip`（或 `xdotool ffmpeg xclip`） | 已在 Deepin 25 X11 实测，两种组合都验证过 |
| Fedora | `sudo dnf install xdotool ImageMagick xclip`（或 `xdotool ffmpeg xclip`） | 未实测，包名一致 |
| Arch / Manjaro | `sudo pacman -S xdotool imagemagick xclip`（或 `xdotool ffmpeg xclip`） | 未实测，ImageMagick 7 走 `magick` |
| openSUSE | `sudo zypper install xdotool ImageMagick xclip`（或 `xdotool ffmpeg xclip`） | 未实测 |

已知差异与处理：

- **ImageMagick 6/7**：自动检测 `import`/`identify`，没有时改用 `magick` 子命令。
- **没有 ImageMagick**：只要有 ffmpeg 就自动降级为纯 ffmpeg 后端（`check` 会写明 `ffmpeg fallback active`），`shot`/`--verify`/`waitfor` 全可用，仅标注类选项（`--grid`/`--mark`/`--cursor`）报错。
- **窗口管理器**：`win activate` 优先 EWMH，失败时回退 `windowfocus + windowraise`；极简 WM 仍可能拒绝聚焦。
- **Wayland**：只能操作/截取 XWayland 窗口，原生 Wayland 内容不可见。
- **多屏 / 负坐标**：X11 root 坐标支持负值，`--crop`、`coord` 都接受负偏移，但未覆盖所有布局。
- **包拆分**：个别发行版的 ImageMagick 拆包，缺 `import` 时用 `magick` 或补装对应子包。

装好先跑一次 `./scripts/xctrl.sh check`（只读，不碰鼠标），它会报告 `session / xdotool / imagemagick / ffmpeg / accessibility / screen`。缺依赖时退出码为 `2`，并直接打印本机包管理器对应的安装命令（例如 `fix: sudo apt install xdotool`），照着装完再跑一次即可。

## 安装

**方式一：skills CLI**

```bash
npx skills add ja-plus/x11-computer-use --skill x11-computer-use -g
```

**方式二：手动 clone（通用）**

```bash
git clone https://github.com/ja-plus/x11-computer-use ~/.claude/skills/x11-computer-use
```

其他 agent 同理：把仓库放进该 agent 的 skills 目录即可，**目录名必须是 `x11-computer-use`**（与 `SKILL.md` 的 `name` 一致）。项目级安装可放到 `.claude/skills/x11-computer-use`。

## 快速开始

```bash
./scripts/xctrl.sh check                 # 环境探测
./scripts/xctrl.sh shot /tmp/screen.png  # 截屏（同时产出 screen.view.jpg）
./scripts/xctrl.sh click --view 640 400  # 按 view 图坐标点击，自动换算
./scripts/xctrl.sh shot /tmp/g.png --grid 200            # 坐标网格
./scripts/xctrl.sh shot /tmp/c.png --cursor              # 叠加当前指针十字
./scripts/xctrl.sh click 100 200         # 左键点击（屏幕坐标）
./scripts/xctrl.sh scroll 960 540 3      # 向下滚 3 格
./scripts/xctrl.sh key ctrl+c            # 组合键
./scripts/xctrl.sh type "hello 世界"      # 中英文默认走剪贴板
./scripts/xctrl.sh act "click view 320 240 ; sleep 0.3 ; key Return"  # 多步宏（view 坐标）
./scripts/xctrl.sh act "click view 320 240 ; waitfor change 960 540 ; shot /tmp/a.png"  # 动作+等待+截图一次往返
./scripts/xctrl.sh shot /tmp/b.png --win 12345 --since /tmp/a.png  # 增量：只看变化区域
./scripts/xctrl.sh ui find "打开" --win 12345 --roles "button,entry"  # AT-SPI 限定窗口/角色（可选）
./scripts/xctrl.sh win search "文件管理"  # 找窗口
./scripts/xctrl.sh log -n 10             # 最近动作日志
```

## 和宿主自带 computer-use 的分工

很多 GUI agent（Cursor / Claude Code 等）自带一个 computer-use：固定 canvas 截图 + 8 个动作。它更省 token、有单飞调度和 recover，适合"看一眼 → 点一下 → 打字"的闭环。本 skill 的价值在它做不到的地方：

| 场景 | 用哪个 |
| :--- | :--- |
| 普通点按、输入、滚动 | 宿主内置 computer-use |
| 只截某个窗口 / 某个区域 | 本 skill `shot --win` / `--crop` |
| 按控件名定位 | 本 skill `ui find` |
| 从界面里抠文本 | 本 skill `clipboard get` |
| 等像素变化 / 等窗口出现 | 本 skill `waitfor` |
| 往输入框塞中文 | 本 skill `type` |
| 点前复核坐标 | 本 skill `shot --mark` / `--grid` / `click --dry-run` |
| 循环里每轮只看变化部分 | 本 skill `shot --since` |

切过来之后记得用默认 view 图 + `click --view`，token 成本和内置版同一量级。

## 截图与坐标

`shot` 默认按原生分辨率截取，同时写一张宽 1280 的预览 `<out>.view.jpg`，并把这套几何记进 state 文件：

```bash
$ ./scripts/xctrl.sh shot /tmp/s.png
saved: /tmp/s.png
image: 3840x2160  screen: 3840x2160  scale: 1.000
view: /tmp/s.view.jpg  image: 1280x720  view-scale: 3.000
open: /tmp/s.view.jpg  (vision input: read this one; click --view <x> <y> takes its coords directly)

$ ./scripts/xctrl.sh click --view 640 400 --dry-run
view (640,400) @3.000 -> screen (1920,1200)
dry-run: would click (1920,1200) button 1 — nothing moved, nothing clicked
```

4K 屏上原生 PNG 的视觉 token 是 view 图的 3~4 倍，所以看图只打开 view；`--no-view` 可关掉预览，`--max-width` 可指定主图宽度。

需要手工换算时老接口仍然可用：`coord <x> <y> <scale> [off_x off_y]`。`--crop` / `--win` 的偏移由 state 记录，`coord --view` 会自动加上，拿到的是屏幕坐标。

推荐把点击绑定到 `shot` 输出的 `shot-id`，坐标取自 `open:` 指向的图片（`--no-view` 时取主图）：

```bash
./scripts/xctrl.sh shot /tmp/settings.png --win 12345
./scripts/xctrl.sh click --shot-id "$SHOT_ID" 240 160 --expect-win '^设置$' --timeout 2
```

将 `SHOT_ID` 替换为上一步返回的 ID。新截图替换坐标状态后，旧 ID 会被拒绝。绑定点击还会检查图内坐标、屏幕尺寸，以及 `--win` 目标是否移动、缩放或被遮挡；全屏和裁剪图不绑定窗口。`--dry-run` 可以检查换算和几何，不会移动指针或检查遮挡。

`--expect-win` 等待新出现的可见窗口，`--expect-win-gone` 等待已有匹配窗口消失；都按窗口标题正则匹配，默认最多等 3 秒，条件满足即返回。超时表示**点击已发出、结果未确认**，不要直接重试。`--verify` 只检查附近的像素变化，基线在指针移动后、点击前采集，不能证明业务操作成功。

供 agent 或脚本调用时，可为 `click` 加 `--json`：标准输出是一条 JSON 结果，诊断信息走标准错误。比如点击已发出，但没有观察到预期窗口：

```json
{"ok":false,"code":"EXPECT_TIMEOUT","action_sent":true,"verified":false,"verification":"window","exit_code":1}
```

`action_sent` 为 `false` 表示未尝试发送点击，`true` 表示 `xdotool` 已报告发送成功，`null` 表示发送状态未知。`verified: null` 表示未验证或无法判断。`ok` 只对应命令退出状态，不代表业务成功；点击已发出或发送状态未知时，应先重新观察再决定是否重试。

### 窗口观察与局部放大

```bash
./scripts/xctrl.sh observe --win 12345 /tmp/settings.png
./scripts/xctrl.sh ui click "保存" --win 12345 --roles "push button" --exact --unique
./scripts/xctrl.sh zoom /tmp/detail.png --shot-id "$SHOT_ID" 160x100+320+200
```

`observe` 一次返回窗口截图和精简的 AT-SPI 控件清单，不切换焦点；截图和控件树分别报告状态，一项不可用时仍返回另一项。`--exact` 按完整名称匹配，不区分大小写；`--unique` 遇到多个匹配便拒绝点击。建议用数字窗口 ID 和控件角色缩小范围。

`zoom` 从已保存的原生分辨率主图裁剪，不重新抓屏。`WxH+X+Y` 使用 `open:` 图片坐标（没有预览时用主图坐标），输出须是新的 `.png` 文件。点击时用新 `shot-id` 和局部图坐标；原窗口绑定和有效期不变，旧 ID 随之失效。已被 `--max-width` 缩小的主图不能用作原图。

点击前不确定坐标时，用 `--mark` 在截图上画红十字：

```bash
./scripts/xctrl.sh shot /tmp/check.png --mark 1600,900
```

截图上的十字中心就是 `click 1600 900` 会命中的位置。

### 窗口截图与增量截图

`--win` 只截单个窗口（客户区），体积通常比全屏小一个数量级；有合成器的桌面下被遮挡也能截全（4K 上 `import -window` 失败时自动回退为按窗口矩形抓屏，被遮挡部分会透出来）。图片坐标是窗口相对坐标，`--view` 换算会自动加窗口 origin。

循环操作时不必每轮分析整张图：`--since` 只保留相对上一张的变化区域（无变化输出 `delta: none`）：

```bash
./scripts/xctrl.sh shot /tmp/b.png --win 12345 --since /tmp/a.png   # delta: none 或 delta: WxH+X+Y
```

`--since` 要求基线与本次的截取配置/尺寸一致（不一致会 WARN 并保留整图）；delta 图坐标先加 `delta:` 行偏移再按 scale/origin 换算；它隐含 `--no-view`、不更新 `--view` state、不与 `--mark`/`--grid`/`--cursor` 同用，且需要 ImageMagick。响应快的应用可设 `XCTRL_FAST=1` 把动作后间歇从 0.2–0.5s 降到 0.05s，慢应用靠 `waitfor`/`--verify` 兜底。

## 性能

4K（3840×2160）实测，稳态多次取中位数：

| 操作 | 耗时 | 说明 |
| :--- | :--- | :--- |
| `shot`（全屏 + view） | **~0.40s** | ffmpeg 一次抓取出两路编码 |
| `shot --no-view` | ~0.32s | |
| `shot --win` | ~0.53s | 按窗口矩形抓屏，比 `import -window` 快 3 倍 |
| `shot --grid` / `--mark` | ~0.50s | 标注画在 view 图上（画 4K 原图要 0.95s） |
| `shot --crop 900x600` | ~0.30s | 小区域保留 `import`，ffmpeg 启动开销划不来；宽度 ≤1280 时主图直接当 view |
| `shot --since`（增量） | ~0.40s / ~0.58s | ImageMagick / ffmpeg 路径；含一次抓屏 + 差异裁剪 |
| `move` / `click` | ~0.10s | 含 flock 单飞与进程启动 |
| `pos` / `log` / `coord` | ~0.05s | |

没有 ffmpeg 时全屏截图约 0.93s（`import` + `convert` 两次编码）。一次「看一眼 → 点一下」的脚本侧开销约 0.9s，其余是模型推理时间。

想进一步压：`click --view` 省掉坐标换算往返；连续多步用 `act` 合并成一次调用（带 `shot`/`waitfor` 感知步骤可把「点→等→看」压成一次往返）；只关心局部时用 `--crop`；循环里用 `--since` 只分析变化区；响应快的应用加 `XCTRL_FAST=1`。

## 目录结构

```
x11-computer-use/
├── SKILL.md                  # skill 入口（frontmatter + 指令）
├── scripts/
│   ├── xctrl.sh              # 核心脚本
│   ├── uidump.py             # AT-SPI 控件树（ui 子命令用）
│   └── selftest.sh           # 非破坏性自检
├── references/
│   └── troubleshooting.md    # 排障与已知坑
├── README.md
├── README.zh-CN.md
└── LICENSE
```

## 自检

```bash
./scripts/selftest.sh
```

47 项检查：环境、截图/缩放/网格、默认 view 预览与 state、`click/coord --view` 换算、`--dry-run` 不动指针、小区域不重复生成 view、`act` 的 view 坐标与感知步骤、`--since` 增量/尺寸回退/state 隔离、`waitfor` 超时、剪贴板读写、锁不阻塞只读命令、`ui` 降级与 `--app/--win/--roles` 过滤等；**不移动鼠标、不点击、不按键**。会临时读写剪贴板（结束后还原），state/journal 走临时目录，不碰真实会话。

`python3 scripts/test_click.py` 用模拟工具验证点击和 JSON 回执。安装 Xvfb、ImageMagick、`xprop`、`xwininfo` 和 GTK 3/AT-SPI 绑定后，可运行 `dbus-run-session -- /usr/bin/python3 scripts/test_x11.py`，在独立虚拟显示中验证 GTK 实际收到的点击次数。两套回归测试都不接触真实桌面。

## 安全约定

- 未经用户明确要求，不主动移动指针、不点击、不截屏
- 鼠标操作会占用用户真实光标，执行前先告知用户并征得同意
- 点击前先截屏确认目标坐标，不确定时用 `--mark` 画十字复核
- 删除、发送、支付等操作先向用户确认
- 每次操作后截屏验证

## 已知限制

- 默认按坐标操作；`ui` 提供 AT-SPI 语义，但需要 `at-spi2-core`，且 Qt/DDE 应用常报 0x0/局部坐标，此时只能当控件清单用，仍要截图定位
- 仅 X11；Wayland 原生窗口不可控
- `type` 默认通过 `xclip`/`xsel` 粘贴到焦点窗口；终端通常需加 `--paste-key ctrl+shift+v`（见 `references/troubleshooting.md`）
- 4K 屏上 `import -window` 常失败，脚本会自动回退成"按窗口矩形抓屏幕"（被遮挡的部分会透出来）；窗口在前台时没有差别
- `--since` 需要 ImageMagick（纯 ffmpeg 兜底时不可用）；基线须与本次截取配置/尺寸一致
- `ui --win` 匹配的是 AT-SPI frame 名：GTK/Chrome 与 X11 标题一致，Qt/DDE 桥常报对象名（如 `DMainWindow`），此时改用 `--app`；`--roles` 的角色名也以实际树为准（DDE 报 `button` 而非 `push button`）

## License

[MIT](LICENSE)
