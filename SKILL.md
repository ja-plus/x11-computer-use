---
name: x11-computer-use
description: "X11 桌面鼠标键盘注入、截屏与语义定位。通过 xdotool 控制鼠标和键盘，通过 ImageMagick 或 ffmpeg 截取全屏、窗口、区域或增量图，支持截图绑定点击、预期窗口等待、剪贴板和 AT-SPI 控件树。操作网页时优先用宿主浏览器工具读取可访问性树、按文本或 DOM 选择器定位、操作元素并验证状态，找不到元素再截图。适用于 GUI 自动化、网页表单、点按钮、读页面、输入文字、移动鼠标、拖拽、滚动、模拟按键、截图、browser automation、computer use、xdotool。"
license: MIT
compatibility: Linux X11 会话（Wayland 下仅对 XWayland 窗口生效）；需要 xdotool 与「截屏后端」任选其一——ImageMagick 6/7（import/identify 或 magick，功能最全）或 ffmpeg（4.4+，x11grab；无 ImageMagick 时自动降级，此时 --grid/--mark/--cursor 不可用）；剪贴板读写需 xclip 或 xsel；ui 子命令需 at-spi2-core（缺失时优雅报错）；已在 Deepin 25、3840×2160 实测。所有系统环境变量都有兜底默认值（DISPLAY 缺省 :0），无需预先 export。
metadata:
  author: ja-plus
  version: 1.8.0
---

# X11 Computer Use

在 Linux X11 桌面上通过 shell 控制鼠标、键盘和截屏。核心脚本是 `<skill>/scripts/xctrl.sh`，封装了 xdotool 与截屏后端（ImageMagick `import` 或 ffmpeg `x11grab`）。

下文 `<skill>` 指本 SKILL.md 所在的 skill 目录，所有相对路径都从该目录解析。

## 网页优先用浏览器语义工具

操作**网页内容**时，先走宿主提供的浏览器工具，不要先跑 `xctrl.sh check` 或截屏。确认目标标签页后，按角色、名称、文本或选择器定位元素，再用元素引用点击或填表；操作后检查预期的提示、字段值或 URL。重名时先用名称、角色和容器缩小范围，不默认选第一项。

按需读 [浏览器工作流与工具速查](references/browser.md)。**浏览器优先，不是强制。** 浏览器工具即使可用，重新观察、换定位方式后仍反复失败或无法可靠验证结果，就主动用 `x11-computer-use` 尝试同一任务，不必等工具不可用。若前一步可能已生效，先通过 X11 观察，不要直接重做。地址栏、系统弹窗、未连接的浏览器也可走桌面流程；浏览器视口坐标不能直接传给 X11 的 `click`。

## 与内置 computer-use 的分工（先读这一节）

宿主如果同时提供内置 `computer-use`，按场景选择；网页内容优先走上面的浏览器流程：

| 你要做的事 | 用哪个 | 原因 |
| :--- | :--- | :--- |
| 看一眼 → 点一下 → 打字，普通应用对话 | **内置 computer-use** | 固定 1280×800 canvas，token 恒定；有单飞调度与 recover，误点可恢复 |
| 只截某个窗口 / 某个区域 | **本 skill** `shot --win` / `--crop` | 内置版只能全屏 |
| 按控件名定位（"那个确定按钮"） | **本 skill** `ui find` | 内置版无语义能力 |
| 从界面里抠文本 | **本 skill** `clipboard get` | 内置版无剪贴板 |
| 等某个像素变化 / 等窗口出现再动手 | **本 skill** `waitfor` | 内置版只有固定时长 wait |
| 点前往输入框塞中文 | **本 skill** `type`（自动走剪贴板） | 内置版对非 ASCII 不可靠 |
| 点前复核坐标对不对 | **本 skill** `shot --mark` / `--grid` | 内置版没有标注能力 |
| 长链路批量操作 | **本 skill** `act` 宏 | 一次 round-trip 跑多步，还可带 `shot`/`waitfor`/`ui` 感知步骤 |
| 循环里每轮只看变化部分 | **本 skill** `shot --since` | 增量裁剪，无变化直接报 `delta: none` |

一句话：**网页先用浏览器语义工具；效果不佳就切 X11，重新观察再决定下一步。**

## 前置检查

首次走 **X11 桌面路径**前跑一次环境探测；只用宿主浏览器工具时跳过：

```bash
<skill>/scripts/xctrl.sh check
```

正常输出包含 `session: x11`、`tool ok : xdotool`、`imagemagick: im6`（或 `im7`）、`tool opt: ffmpeg (...)`、`screen: 3840x2160`。若是 Wayland 会话，注入与截图都只覆盖 XWayland 窗口，须提前告知用户。

**没有 ImageMagick 时也能用**：只要有 ffmpeg，`check` 会显示 `imagemagick: MISSING (ffmpeg fallback active ...)`。此时 `shot`（全屏/`--crop`/`--win`/`--max-width`/view 预览）、`click --verify`、`waitfor change` 全部照常工作，差异只有两点：

- `--grid` / `--mark` / `--cursor` 画不了（要绘图能力），会在截图**之前**直接报错，不浪费一次抓屏。
- `--verify` / `waitfor change` 只能给出「变了 / 没变」的字节级判定，没有 `compare -metric AE` 的像素计数。

两者都缺时 `check` 会 `exit 2` 并提示装哪个；`XCTRL_NO_FFMPEG=1` 与「无 ImageMagick」同时成立也会明确报错，不会静默失败。

可选：跑一次不产生鼠标动作的自检（会截一张图到临时目录后删除）：

```bash
<skill>/scripts/selftest.sh
```

## 依赖缺失时怎么办（agent 必读）

刚装好的 skill 常在依赖不全的机器上被直接调用。这时**先诊断，别硬上**：

1. **先探测**：动任何指针/键盘之前跑 `check`（纯只读，不碰鼠标、不截屏）。
2. **缺依赖就停手**：`check` 退出码 `2` 表示环境不可用。此时不要重试动作命令、不要凭坐标盲点、更不要声称"已点击成功"——缺 xdotool 时连屏幕分辨率都取不到，硬做只会得出错误结论。
3. **照报错里的 `fix:` 执行**：脚本会按本机包管理器（apt-get / dnf / pacman / zypper / apk）打印确切命令：
   ```
   ERROR: 'xdotool' not found in PATH (exit 2)
     fix: sudo apt install xdotool
     then: /path/to/xctrl.sh check
   ```
4. **装包交给用户**：`sudo` 要密码，agent 不代为执行。把命令原样给用户，并说清各自的作用（xdotool 管指针/键盘，ImageMagick **或** ffmpeg 管截屏）。
5. **装完复核**：用户装好后重跑 `check`，看到 `tool ok : xdotool`、`screen:` 再继续。
6. **只缺 ImageMagick 但有 ffmpeg 不算缺依赖**：照常干活，只需告知 `--grid`/`--mark`/`--cursor` 不可用（见上节）。

两个都不装是**不可用**，不是"功能少一点"：`click`/`move`/`type` 全部依赖 xdotool，一条命令也发不出去。

## 使用约定（重要）

- **未经用户明确要求，不主动移动指针、不点击、不截屏。**
- **会占用真实鼠标**：`move`/`click`/`drag` 移动的就是用户当前光标，操作期间用户无法正常用鼠标；键盘输入进入当前焦点窗口。执行前先告知用户。
- 桌面坐标点击前先用截图确认位置；语义动作则先确认目标元素及其所属窗口或标签页。
- **截完只看 view 图**（`<out>.view.jpg`），别无谓地打开原生 4K PNG；坐标一律用 `click --view` 喂回去，不要手工乘 scale。
- 涉及删除、发送、支付等破坏性/外发性操作的点击，先向用户确认再执行。
- 每次操作后验证预期结果：网页优先检查元素、文本、URL 或字段状态，桌面按需检查窗口条件或截图。不要假设点击生效。
- 脚本失败会返回非零并打印 `ERROR:`；先重新观察并定位，不要盲目重试同一个目标。

## X11 桌面工作流

1. **先语义后图像**：有 AT-SPI 时先 `ui find "<按钮文字>" --exact --win <id>`，可用 `--roles` 缩小范围。用 `ui click "<按钮文字>" --exact --unique --win <id>`，遇到歧义或几何不可信时先重新定位。需要同时看图和控件时用 `observe --win <id> <out>`；只需更细的图像时用 `zoom` 裁剪现有截图。
2. 视觉兜底时截屏：`shot /tmp/screen.png`（只关心某个应用就加 `--win <id|标题>`）。脚本默认同时写出 `/tmp/screen.view.jpg`（宽 1280）并在输出里给出 `view-scale`，**看图只打开这张 view 图**——原生 4K PNG 的视觉 token 是它的 3~4 倍
3. 在 view 图上量坐标，直接 `click --view <x> <y>`：脚本读上一次 shot 记录的 `view-scale` 和偏移自动换算成屏幕坐标，**不用手算**。坐标拿不准就重截一张 `shot /tmp/s.png --grid`，网格标签已经是屏幕坐标
4. 执行动作，**把「动作→等待→截图」合并成一条 `act`**（省模型往返）：`act "click view 320 240 ; waitfor change 960 540 ; shot /tmp/a.png --win 12345"`；宏内 `click view <x> <y>` 用 view 坐标，不写 `view` 则按屏幕坐标
5. 验证结果：`click --verify` 自动对比点击点周边像素；等 UI 响应用 `waitfor change` / `waitfor win` 代替盲目 sleep
6. **循环里用增量截图**：下一轮 `shot /tmp/b.png --win <id> --since /tmp/a.png`，只把变化区域交给模型；`delta: none` 表示界面没变，可直接跳过分析（增量图不更新 `--view` state，坐标按 `delta:` 行偏移手算）

响应快的应用可设 `XCTRL_FAST=1` 把动作后固定间歇从 0.2–0.5s 降到 0.05s；慢应用不要开，靠 `waitfor`/`--verify` 兜底。

## 坐标（v1.6 起不用手算）

`shot` 会把本次截图的几何写进 state 文件（`/run/user/<uid>/xctrl-state_*.sh`，按 DISPLAY 隔离），后面的换算命令直接读它：

```bash
$S shot /tmp/s.png                  # 默认产出 /tmp/s.view.jpg
# image: 3840x2160  screen: 3840x2160  scale: 1.000
# view: /tmp/s.view.jpg  image: 1280x720  view-scale: 3.000
# open: /tmp/s.view.jpg  (vision input: read this one; click --view <x> <y> takes its coords directly)

$S click --view 640 400             # view 图坐标 -> 屏幕 (1920,1200) 后点击
$S coord --view 640 400             # 只换算，不点击 -> 1920 1200
$S state                            # 看上次 shot 的 scale/偏移/时间
```

需要手工换算时（老接口）仍然可用：

```bash
$S coord 800 450 2.0                # -> 1600 900
$S coord 100 80 2.0 100 100         # crop 时带上偏移 -> 300 260
```

`--crop` 的输出带 `crop offset: +X+Y`；`--win` 的输出带 `window origin: +X+Y`——这两种情况下 `coord --view` / `click --view` **都会自动加上偏移**，拿到的是屏幕坐标。

state 只代表**最近一次** shot。如果中途用户动过窗口、切了工作区，先重新截一张再用 `--view`，别拿旧 state 点。

截图格式由扩展名决定（`.png` / `.jpg`）；JPEG 可用 `--quality 80` 控制质量。**不要拿 view 图的坐标直接喂给不带 `--view` 的 `click`。**

## 命令速查

```bash
S=<skill>/scripts/xctrl.sh

$S check                      # 环境探测（X11/工具/分辨率）
$S pos                        # 当前指针位置
$S move <x> <y>               # 移动指针（不点击）
$S click <x> <y> [button]     # 移动+点击；button 1=左 2=中 3=右
$S click --view <x> <y>       # 坐标取自 view 图，自动换算后点击
$S click --shot-id <id> <x> <y> --expect-win '^设置$' --timeout 2  # 绑定截图并等待新窗口
$S click --json --shot-id <id> <x> <y> # stdout 为 JSON，区分发送和验证状态
$S click --view <x> <y> --dry-run  # 只打印换算结果，不动鼠标（验证坐标用）
$S click <x> <y> --verify     # 点击并对比点击点周边像素；无变化输出 WARN
$S dclick <x> <y>             # 双击
$S rclick <x> <y>             # 右键
$S drag <x1> <y1> <x2> <y2>   # 拖拽
$S scroll <x> <y> <clicks>    # 移动+滚轮；正数向下滚，负数向上滚
$S act "click view 320 240 ; sleep 0.5 ; key Return"  # 宏：view 坐标，一条命令跑多步
$S act "click view 320 240 ; waitfor change 960 540 ; shot /tmp/a.png --win 12345"  # 宏含感知步骤，一次往返闭环
$S type "<text>"              # 向焦点窗口输入文本；中英文默认走剪贴板
$S type --paste-key ctrl+shift+v "<text>"  # 终端里粘贴键通常是 ctrl+shift+v
$S type --no-clipboard "hello" # 逐字发送按键；支持 Fcitx/Fcitx5 和 IBus 直输
$S key ctrl+c                 # 按键组合（ctrl+c / Return / alt+F4 / super）
$S clipboard get              # 读剪贴板文本（精确拿取 GUI 里的文本内容）
$S clipboard set "<text>"     # 写剪贴板；省略参数时从 stdin 读
$S waitfor win "<标题>"        # 阻塞等待匹配窗口出现（默认 10s 超时）
$S waitfor change <x> <y>     # 阻塞等待 (x,y) 附近像素变化（等 UI 响应）
$S ui tree                    # AT-SPI 语义控件树（角色/名称/坐标）
$S ui tree --win <id|标题> --roles "button,entry"   # 只走目标窗口的可操作控件（省 DBus 往返与 token）
$S ui find "<按钮文字>"        # 按名称找控件，输出 center=(x,y)；同样支持 --app/--win/--roles
$S ui click "<按钮文字>" --exact --unique --win <id>  # 完整名匹配；多个匹配则不点
$S observe --win <id> /tmp/window.png  # 窗口截图 + 精简 AT-SPI 控件；不切换焦点
$S zoom /tmp/detail.png --shot-id <id> 160x100+320+200  # 按预览坐标裁剪原图并返回新 ID
$S win search "<标题关键词>"    # 列出匹配窗口：id | 几何 | 标题
$S win list                   # 列出所有可见窗口（最上层在前）
$S win activate <id|标题>      # 激活（聚焦+置顶）窗口
$S win geom <id|标题>          # 查询窗口几何
$S shot /tmp/out.png          # 全屏截图（原生 + 自动 view.jpg）
$S shot /tmp/out.png --win <id|标题>          # 截单个窗口
$S shot /tmp/out.png --crop 800x600+100+100   # 截区域
$S shot /tmp/out.png --delay 2                # 延迟 2 秒再截（等动画/弹窗）
$S shot /tmp/out.png --max-width 1920         # 指定主图宽度（仍会另出 view）
$S shot /tmp/out.png --cursor                 # 叠加当前指针十字（截屏不带光标）〔需 ImageMagick〕
$S shot /tmp/out.png --no-view                # 不生成 view 预览
$S shot /tmp/out.png --dual /tmp/v.jpg        # 自定义 view 路径
$S shot /tmp/out.png --grid 200               # 叠加坐标网格（标签=屏幕坐标）〔需 ImageMagick〕
$S shot /tmp/out.jpg --quality 80             # JPEG + 质量
$S shot /tmp/out.png --mark 1600,900           # 画十字复核目标坐标〔需 ImageMagick〕
$S shot /tmp/b.png --win 12345 --since /tmp/a.png  # 增量：只保留相对上一张的变化区域〔需 ImageMagick〕
XCTRL_FAST=1 $S act "..."     # 动作后间歇 0.2-0.5s -> 0.05s（仅响应快的应用）
$S coord <img_x> <img_y> <scale> [off_x off_y] # 图片坐标 -> 屏幕坐标
$S coord --view <x> <y>       # 用上次 shot 的 view 几何换算
$S state                      # 上次 shot 的 scale/偏移/时间
$S log -n 20                  # 最近 20 条动作日志（含退出码/耗时）
```

## 已知坑

- **4K 屏（3840×2160）**：`import -window <id>` 在合成器/4K 上经常报 "missing an image filename" 而失败；现在会自动回退成"按窗口矩形抓屏幕"，但**被遮挡的部分会透出来**。窗口在前台时没有差别。
- **按标题选窗口取面积最大者**：Electron / Qt / GTK 应用常带 10x10 的隐藏辅助窗口且标题相同，早期版本 `head -1` 会选中它（现在不会）。要精确指定就直接传窗口 id。
- **默认别打开原生 PNG**：`shot` 会额外写 `view.jpg`（1280 宽），视觉输入用它；原生 PNG 只在需要逐像素核对时看。一张 4K PNG 的 token 是 view 的 3~4 倍。
- **缩放后坐标**：不带 `--view` 的 `click` 必须乘 `scale`；用 `click --view` / `coord --view` 则由脚本换算，别两边都乘一次（会 double-scale）。
- **state 只代表最近一次 shot**：窗口被移动/工作区切换过，先重截再用 `--view`。`state` 命令能看这条记录有多旧。
- **截屏不画光标**：`import` 与 ffmpeg 抓屏都不含指针；想知道指针在哪，用 `shot --cursor`（自动叠加十字）或 `pos`。
- **pkexec/相对路径**：用 pkexec 提权时命令参数必须用绝对路径。
- **键名**：xdotool 用 X keysym 名（Return、Escape、Tab、space、super 等），不是 "enter"。
- **输入延迟**：脚本已内置 move→click 同步与 0.2–0.3s 间歇；对慢响应的窗口，动作后额外 `sleep` 再截屏。
- **文本输入**：`type` 默认通过剪贴板粘贴中英文，避免逐键输入被输入法截获，并尝试恢复原剪贴板文本。终端通常用 `--paste-key ctrl+shift+v`。没有 `xclip`/`xsel` 时会警告并回退逐键输入；也可用 `--no-clipboard` 显式选择逐键输入。
- **逐键模式**：临时停用已激活的 Fcitx/Fcitx5，或把 IBus 切到匹配当前 XKB 布局及变体的直输引擎；结束后尝试恢复。不支持或无法识别的输入法仍可能截获按键。如果 IBus 无法唯一匹配布局，可用 `XCTRL_IBUS_DIRECT_ENGINE` 指定 `ibus list-engine` 中合适的 `xkb:` 引擎。已有候选词可能被清除，不要在用户正打字时使用。
- **盲点复核**：不确定坐标时先 `shot --mark <x>,<y>`，截图上的红十字就是即将点击的位置；或用 `--grid` 直接按刻度读坐标。想验证换算链路又不想真的点，用 `click --view <x> <y> --dry-run`（只打印换算结果，不动鼠标）。
- **`--verify` 的 WARN 不一定是点空**：只改变焦点/悬停态的点击不会产生像素变化；看到 WARN 先重新截屏确认，不要盲目重试。
- **`clipboard get` 只返回文本**：剪贴板里是图片/文件时读不到内容。
- **网格标签即屏幕坐标**：`--grid` 画在截图上的数字已经是屏幕坐标系（含 crop 偏移换算），照着报坐标即可，不需要再乘 scale。
- **`act` 宏不做 shell 引号解析**：步骤按空白切分，`type` 的文本不能带空格或引号（引号会被原样输入）；含空格/分号的文本请单独调用 `type`。宏内 `click view <x> <y>` 用上次截图的 view 坐标，其余步骤用屏幕坐标。宏里的步骤不会单独记 journal，只记 `act` 一条。
- **`ui` 语义树需要 at-spi2-core**：未安装时报错并提示；`check` 会报告 `accessibility: ok/off`。GTK 应用可能还需 `GTK_MODULES=gail:atk-bridge`、Qt 应用需 `QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1` 并重启应用才暴露控件树。
- **DDE/Qt 应用的几何不可信（实测）**：Qt bridge 能给出控件名（`ui find` 有用），但窗口 frame 报 0x0、菜单项坐标是弹层局部值——`uidump` 会把这类元素标为 `center=none`，`ui click` 拒绝执行并提示回退。工作流：`ui find` 拿控件清单 → `shot --grid` 视觉定位 → 坐标点击。GTK/Electron 应用几何通常可信，`ui click` 可直接用。
- **截图绑定与结果等待**：有 `shot-id` 时优先用 `click --json --shot-id <id>`；对明确的窗口结果用 `--expect-win` / `--expect-win-gone`。`action_sent: true` 或 `null` 时，即使 `ok: false` 也要先重新观察，不要连点重试。`verified` 只表示指定的窗口或像素条件，不证明业务成功。`zoom` 新 ID 沿用原截图有效期，不能让旧画面变新。
- **`--view` 的 `view-scale`**：view 图坐标 × view-scale + 偏移 = 屏幕坐标；`--crop`/`--win` 的偏移由脚本记录并自动加。
- **只有 ffmpeg、没有 ImageMagick 时**：`shot` 全部变体照常（含 `--win`，用 x11grab 直接抓窗口 id），但 `--grid`/`--mark`/`--cursor` 会在抓屏前报错，`--verify`/`waitfor change` 只输出「变了/没变」而无像素计数。这是设计上的降级，不是故障。
- **view 不放大**：窗口比 1280 窄时 view 保持原尺寸（`view-scale` = 1.000），别把 1280 当成固定宽度去反推。
- **`--since` 基线要同配置同尺寸**：上一张与本次的截取方式（`--win`/`--crop`/`--max-width`）须一致，尺寸不同会 WARN 并保留整图；`delta: none` 表示界面没变。delta 图坐标是局部值：屏幕 = 上方 origin + (delta 偏移 + 图片坐标) × scale；它隐含 `--no-view` 且**不更新 `--view` state**（别拿旧 state 点增量图）；不与 `--mark`/`--grid`/`--cursor` 同用，且需 ImageMagick。
- **`--roles` 的角色名以实际树为准**：不同 toolkit 报名不同（实测 DDE 的 GTK/Qt 桥报 `button` 而非 `push button`）；先 `ui tree --win <id>` 看一眼再填过滤值。
- **`ui --win` 匹配的是 AT-SPI frame 名，不是 X11 标题**：GTK/Chrome 通常两者一致；Qt/DDE 桥常报对象名（如 `DMainWindow`），此时会报 `no AT-SPI frame title` 并提示改用 `--app <应用名>`。传 X11 id 时脚本先 `getwindowname` 转标题再匹配。
- **`XCTRL_FAST` 只缩动作间歇**：`waitfor` 轮询间隔不变；慢应用开了可能点空，须配合 `click --verify` / `waitfor` 复核。

更多排障细节见 `references/troubleshooting.md`。

## 并发、日志、退出码

- **单飞锁**：`move/click/dclick/rclick/drag/scroll/type/key/act` 会自动用 `flock` 串行化（锁文件按 DISPLAY 隔离），两个 agent 不会互相抢光标；只读命令（`shot/pos/coord/state/log/check`）从不排队。锁等待上限 60s，可用 `XCTRL_LOCK_WAIT` 调整。
- **动作日志**：每次调用追加一行 JSONL 到 `${XDG_RUNTIME_DIR:-/tmp}/xctrl-journal<display>.jsonl`（ts / cmd / args / exit / ms），用 `log -n 20` 回看，`log path` 拿文件路径。超过 500 行自动截到 400 行。
- **退出码**：`0` 成功，`1` 用法/动作失败，`2` 环境问题（无 DISPLAY、缺工具），`4` 目标窗口/控件未找到。看到 `2` 不要重试，先 `check`。
- 逃生开关：`XCTRL_NO_LOCK=1` 跳过锁，`XCTRL_NO_JOURNAL=1` 不写日志，`XCTRL_STATE_DIR=/path` 换 state 目录。

## 性能与耗时（本机 4K 实测）

抓屏优先走 ffmpeg（一次抓取同时产出原生图 + view），没有 ffmpeg 时回退 ImageMagick `import`；反过来的组合（只有 ffmpeg、没有 ImageMagick）同样成立 —— 抓屏、缩放、区域比对全部由 ffmpeg 承担：

| 操作 | 耗时 | 说明 |
| :--- | :--- | :--- |
| `shot`（全屏 + view） | **~0.40s** | 一次 x11grab 出两路编码；v1.6.0 是 1.07s |
| `shot --no-view` | ~0.32s | |
| `shot --win` | ~0.53s | 按窗口矩形抓屏（比 `import -window` 快 3 倍） |
| `shot --grid` / `--mark` | ~0.50s | 标注画在 view 上；画 4K 原图要 0.95s |
| `shot --crop 900x600` | ~0.30s | 小区域 `import` 更快；宽度 ≤1280 时不再另生成 view，主图即 view |
| `shot --max-width 1920` | ~0.70s | 多一次缩放转码，非默认路径 |
| `shot --since`（增量） | ~0.40s / ~0.58s | ImageMagick / ffmpeg 路径；含一次抓屏 + 差异裁剪，`delta: none` 时开销相同 |
| `move` / `click` | ~0.10s | 含 flock 与 bash 启动 |
| `pos` / `log` / `coord` | ~0.05s | |

一次「看一眼 → 点一下 → 再看一眼」的脚本侧开销约 **0.9s**，其余时间在模型推理。参考：同类 ffmpeg + lossless WebP 链路单张 1280 图约 0.52s，我们 0.40s 出两张。

想更快：`click --view` 省掉换算往返；连续多步用 `act` 合并成一次调用（还能带 `shot`/`waitfor` 感知步骤，把「点→等→看」压成一次往返）；区域操作优先 `--crop`（比全屏快一半）；循环里用 `--since` 只分析变化区；响应快的应用加 `XCTRL_FAST=1`。`XCTRL_NO_FFMPEG=1` 可强制回退（回退后全屏截图约 0.93s，但需装着 ImageMagick，否则直接报错）。

## 局限（须如实告知用户）

- 坐标默认靠截图推断；AT-SPI 可用时能按控件名定位，但 DDE/Qt 应用只信名字不信坐标。
- 仅 X11 可用；Wayland 下只影响 XWayland 应用。
- 动的是用户真实光标，没有独立后台指针；操作期间用户无法正常用鼠标。
- 没有 ImageMagick 时（纯 ffmpeg 兜底）：`--grid`/`--mark`/`--cursor`/`--since` 不可用；`--verify`/`waitfor change` 只回答「变了/没变」，没有像素计数。
- view 预览永不放大：窗口比 1280 窄时 view 就是原始尺寸（`view-scale` 相应变成 1.000）。
