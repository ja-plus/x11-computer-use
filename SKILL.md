---
name: x11-computer-use
description: "X11 桌面鼠标键盘注入与截屏控制。通过 xdotool 控制指针移动/点击/拖拽/滚轮/键盘输入，通过 ImageMagick import 截取全屏/窗口/区域/增量变化（--since）；支持坐标网格复核（--grid）、点击像素验证（--verify）、双输出截图（--dual）、条件等待（waitfor）、含感知步骤的宏序列（act）、剪贴板读写、AT-SPI 语义控件树（ui tree/find/click，--app/--win/--roles 过滤）。当用户要求操作 GUI、点击界面元素、自动化桌面操作、截屏查看屏幕内容、移动鼠标、滚动页面、模拟键盘按键时使用。Trigger words: 控制鼠标、点击、点一下、拖拽、滚动、滚轮、模拟按键、输入文字到窗口、截屏、看屏幕、GUI automation, click, move mouse, scroll, screenshot, xdotool."
license: MIT
compatibility: Linux X11 会话（Wayland 下仅对 XWayland 窗口生效）；需要 xdotool 与 ImageMagick 6/7（import/identify 或 magick）；剪贴板读写需 xclip 或 xsel；ui 子命令需 at-spi2-core（缺失时优雅报错）；已在 Deepin 25、3840×2160 实测。
metadata:
  author: ja-plus
  version: 1.6.0
---

# X11 Computer Use

在 Linux X11 桌面上通过 shell 控制鼠标、键盘和截屏。核心脚本是 `<skill>/scripts/xctrl.sh`，封装了 xdotool 与 ImageMagick `import`。

下文 `<skill>` 指本 SKILL.md 所在的 skill 目录，所有相对路径都从该目录解析。

## 前置检查

首次使用前跑一次环境探测：

```bash
<skill>/scripts/xctrl.sh check
```

正常输出包含 `session: x11`、`tool ok : xdotool`、`imagemagick: im6`（或 `im7`）、`screen: 3840x2160`。若是 Wayland 会话，注入与截图都只覆盖 XWayland 窗口，须提前告知用户。

可选：跑一次不产生鼠标动作的自检（会截一张图到临时目录后删除）：

```bash
<skill>/scripts/selftest.sh
```

## 使用约定（重要）

- **未经用户明确要求，不主动移动指针、不点击、不截屏。**
- **会占用真实鼠标**：`move`/`click`/`drag` 移动的就是用户当前光标，操作期间用户无法正常用鼠标；键盘输入进入当前焦点窗口。执行前先告知用户。
- 点击前必须先截屏（或用 `win search` 拿窗口几何）确认目标坐标；纯坐标盲点不可靠。
- 涉及删除、发送、支付等破坏性/外发性操作的点击，先向用户确认再执行。
- 每次操作后用截屏验证结果，不要假设点击生效。
- 脚本失败会返回非零并打印 `ERROR:`；看到错误不要重试同样的坐标，先重新截屏定位。

## 标准工作流

1. **先语义后图像**：有 AT-SPI 时先 `ui find "<按钮文字>" --win <id|标题>`（加 `--roles "button,entry"` 更省），拿到 `center=(x,y)` 就直接 `ui click`，全程不用截图；Qt/DDE 几何不可信或无控件树时才走视觉
2. 视觉兜底时**截窗口不截全屏**：`shot /tmp/w.jpg --win <id|标题> --quality 80`（体积约为全屏的十几分之一）；需要全屏时用 `--dual /tmp/view.jpg --dual-width 1280` 一条命令产出原生 PNG（点击换算用）+ 缩小 JPG（看图用）
3. 用图片查看工具打开截图定位坐标。**坐标拿不准时重截一张加 `--grid`**：网格标签就是屏幕坐标，按刻度报坐标能显著减小误差
4. 执行动作，**把「动作→等待→截图」合并成一条 `act`**（省模型往返）：`act "click 960 540 ; waitfor change 960 540 ; shot /tmp/a.jpg --win 12345 --quality 80"`；多步输入同理 `act "click 960 540 ; type hi ; key Return"`
5. 验证结果：`click --verify` 自动对比点击点周边像素；等 UI 响应用 `waitfor change` / `waitfor win` 代替盲目 sleep
6. **循环里用增量截图**：下一轮 `shot /tmp/b.jpg --win <id> --since /tmp/a.jpg`，只把变化区域交给模型；输出 `delta: none` 表示界面没变，可直接跳过分析

响应快的应用可设 `XCTRL_FAST=1` 把动作后固定间歇从 0.2–0.5s 降到 0.05s；慢应用不要开，靠 `waitfor`/`--verify` 兜底。

若截图用了 `--max-width`（缩小截图），**必须先换算坐标**：把截图上量到的坐标乘以输出里的 `scale`，再用 `coord` 命令算一遍，见下节。

## 截图与坐标（重要）

`shot` 默认按原生分辨率截取，图片坐标 = 屏幕坐标，可直接点击。

为了让视觉输入更省 token，可以缩小截图：

```bash
$S shot /tmp/s.png --max-width 1920
# saved: /tmp/s.png
# image: 1920x1080  screen: 3840x2160  scale: 2.000
```

此时截图上量到的 `(800, 450)` 对应屏幕 `(1600, 900)`，用脚本换算：

```bash
$S coord 800 450 2.0          # -> 1600 900
```

`--crop` 截图时，输出会带 `crop offset: +X+Y`，屏幕坐标 = `(X,Y) + 图片坐标 * scale`，用第 4、5 个参数传偏移：

```bash
$S coord 100 80 2.0 100 100   # -> 300 260
```

截图格式由扩展名决定（`.png` / `.jpg`）；JPEG 可用 `--quality 80` 控制质量。**不要用缩小后的截图坐标直接 click。**

## 命令速查

```bash
S=<skill>/scripts/xctrl.sh

$S check                      # 环境探测（X11/工具/分辨率）
$S pos                        # 当前指针位置
$S move <x> <y>               # 移动指针（不点击）
$S click <x> <y> [button]     # 移动+点击；button 1=左 2=中 3=右
$S click <x> <y> --verify     # 点击并对比点击点周边像素；无变化输出 WARN
$S dclick <x> <y>             # 双击
$S rclick <x> <y>             # 右键
$S drag <x1> <y1> <x2> <y2>   # 拖拽
$S scroll <x> <y> <clicks>    # 移动+滚轮；正数向下滚，负数向上滚
$S act "click 960 540 ; sleep 0.5 ; key Return"   # 宏：一条命令跑多步
$S act "click 960 540 ; waitfor change 960 540 ; shot /tmp/a.jpg --win 12345"  # 宏含感知步骤，一次往返闭环
$S type "<text>"              # 向焦点窗口输入文本；非 ASCII 自动走剪贴板
$S type --paste-key ctrl+shift+v "<text>"  # 终端里粘贴键通常是 ctrl+shift+v
$S key ctrl+c                 # 按键组合（ctrl+c / Return / alt+F4 / super）
$S clipboard get              # 读剪贴板文本（精确拿取 GUI 里的文本内容）
$S clipboard set "<text>"     # 写剪贴板；省略参数时从 stdin 读
$S waitfor win "<标题>"        # 阻塞等待匹配窗口出现（默认 10s 超时）
$S waitfor change <x> <y>     # 阻塞等待 (x,y) 附近像素变化（等 UI 响应）
$S ui tree                    # AT-SPI 语义控件树（角色/名称/坐标）
$S ui tree --win <id|标题> --roles "button,entry"   # 只走目标窗口的可操作控件（省 DBus 往返与 token）
$S ui find "<按钮文字>"        # 按名称找控件，输出 center=(x,y)；同样支持 --app/--win/--roles
$S ui click "<按钮文字>"       # 语义点击第一个匹配控件的中心；支持 --app/--win 限定范围
$S win search "<标题关键词>"    # 列出匹配窗口：id | 几何 | 标题
$S win list                   # 列出所有可见窗口（最上层在前）
$S win activate <id|标题>      # 激活（聚焦+置顶）窗口
$S win geom <id|标题>          # 查询窗口几何
$S shot /tmp/out.png          # 全屏截图（原生分辨率）
$S shot /tmp/out.png --win <id|标题>          # 截单个窗口
$S shot /tmp/out.png --crop 800x600+100+100   # 截区域
$S shot /tmp/out.png --delay 2                # 延迟 2 秒再截（等动画/弹窗）
$S shot /tmp/out.png --max-width 1920         # 缩小截图（记得换算坐标）
$S shot /tmp/out.png --dual /tmp/v.jpg        # 一次截屏额外产缩小 JPG（省一半时间）
$S shot /tmp/out.png --grid 200               # 叠加坐标网格（标签=屏幕坐标）
$S shot /tmp/out.jpg --quality 80             # JPEG + 质量
$S shot /tmp/out.png --mark 1600,900           # 画十字复核目标坐标
$S shot /tmp/b.png --win 12345 --since /tmp/a.png  # 增量：只保留相对上一张的变化区域
XCTRL_FAST=1 $S act "..."     # 动作后间歇 0.2-0.5s -> 0.05s（仅响应快的应用）
$S coord <img_x> <img_y> <scale> [off_x off_y] # 图片坐标 -> 屏幕坐标
```

## 已知坑

- **4K 屏（3840×2160）**：截单窗口 `import -window <id>` 可能失败；区域截图走 `--crop`（root + crop）最稳。
- **缩放后坐标**：用了 `--max-width` 就必须乘 `scale`，否则点击会落在屏幕左上方一半的位置。
- **pkexec/相对路径**：用 pkexec 提权时命令参数必须用绝对路径。
- **键名**：xdotool 用 X keysym 名（Return、Escape、Tab、space、super 等），不是 "enter"。
- **输入延迟**：脚本已内置 move→click 同步与 0.2–0.3s 间歇；对慢响应的窗口，动作后额外 `sleep` 再截屏。
- **非 ASCII 文本**：`type` 检测到中文/emoji 会自动改用剪贴板并恢复原剪贴板；终端里粘贴键通常是 `ctrl+shift+v`，用 `--paste-key` 指定。
- **盲点复核**：不确定坐标时先 `shot --mark <x>,<y>`，截图上的红十字就是即将点击的位置；或用 `--grid` 直接按刻度读坐标。
- **`--verify` 的 WARN 不一定是点空**：只改变焦点/悬停态的点击不会产生像素变化；看到 WARN 先重新截屏确认，不要盲目重试。
- **`clipboard get` 只返回文本**：剪贴板里是图片/文件时读不到内容。
- **网格标签即屏幕坐标**：`--grid` 画在截图上的数字已经是屏幕坐标系（含 crop 偏移换算），照着报坐标即可，不需要再乘 scale。
- **`act` 宏不做 shell 引号解析**：步骤按空白切分，`type` 的文本不能带空格或引号（引号会被原样输入）；含空格/分号的文本请单独调用 `type`。
- **`ui` 语义树需要 at-spi2-core**：未安装时报错并提示；`check` 会报告 `accessibility: ok/off`。GTK 应用可能还需 `GTK_MODULES=gail:atk-bridge`、Qt 应用需 `QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1` 并重启应用才暴露控件树。
- **DDE/Qt 应用的几何不可信（实测）**：Qt bridge 能给出控件名（`ui find` 有用），但窗口 frame 报 0x0、菜单项坐标是弹层局部值——`uidump` 会把这类元素标为 `center=none`，`ui click` 拒绝执行并提示回退。工作流：`ui find` 拿控件清单 → `shot --grid` 视觉定位 → 坐标点击。GTK/Electron 应用几何通常可信，`ui click` 可直接用。
- **`--dual` 的 `view-scale`**：view 图上的坐标 × view-scale（crop 时再加偏移）= 屏幕坐标，与主图 `scale` 的换算方式相同。
- **`--since` 基线要同配置同尺寸**：上一张与本次的截取方式（`--win`/`--crop`/`--max-width`）须一致，尺寸不同会 WARN 并保留整图；`delta: none` 表示界面没变。delta 图坐标是局部值：先加 `delta:` 行里的偏移，再按 scale/crop/窗口偏移换算；不与 `--mark`/`--grid`/`--dual` 同用。
- **`--roles` 的角色名以实际树为准**：不同 toolkit 报名不同（实测 DDE 的 GTK/Qt 桥报 `button` 而非 `push button`）；先 `ui tree --win <id>` 看一眼再填过滤值。
- **`ui --win` 匹配的是 AT-SPI frame 名，不是 X11 标题**：GTK/Chrome 通常两者一致；Qt/DDE 桥常报对象名（如 `DMainWindow`），此时会报 `no AT-SPI frame title` 并提示改用 `--app <应用名>`。传 X11 id 时脚本先 `getwindowname` 转标题再匹配。
- **`XCTRL_FAST` 只缩动作间歇**：`waitfor` 轮询间隔不变；慢应用开了可能点空，须配合 `click --verify` / `waitfor` 复核。

更多排障细节见 `references/troubleshooting.md`。

## 局限（须如实告知用户）

- 语义能力依赖 AT-SPI：未装 at-spi2-core、或应用未暴露控件树（部分 Qt/Electron 默认关闭）时，退回纯坐标视觉定位。
- 仅 X11 可用；Wayland 下只影响 XWayland 应用。
- 不做 OCR 与图像理解：坐标来自控件树或截图推断，文本内容靠 `clipboard get` 或语义树拿。
