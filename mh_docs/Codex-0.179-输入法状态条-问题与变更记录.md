# Codex 0.179 输入法状态条问题与变更记录

| 项目 | 内容 |
| --- | --- |
| 对象 | Codex 0.179 TUI 输入法状态条及其法桥状态来源 |
| 文档性质 | 问题分析、变更设计与验证记录 |
| 记录日期 | 2026-12-22 |
| 关联需求 | `QINT-IME-001` |
| 外部依赖 | 法桥（faqiao / ime-qiao）；法桥侧修复见第 7 节（法桥仓库 `874ffbe`） |

## 1. 结论

输入法状态条出现的三个问题属于法桥状态采集或字段映射：

1. Caps Lock 不能稳定显示；
2. 全角/半角更新延迟，常要按 Shift 切换中英后才回读；
3. 中英文标点显示错误。

Codex 对 `EVENT STATE` 的解析、完整状态比较、主动请求重绘和绘制链路均正常，不对法桥状态做
猜测修正。

Codex 的显示规则已改为：整条输入框底边线用颜色表示中/英/A，全角/半角和标点用靠左的
非颜色字符嵌入底边线。详细需求仍以 `Codex定制需求规格说明书.md` 的 `QINT-IME-001` 为准。

## 2. 检测环境

- 本机输入法：搜狗输入法 `16.1.0.2981`，进程包括 `SogouImeBroker.exe` 和
  `SogouCloud.exe`。
- 法桥程序：`C:\Users\wj\AppData\Local\nvim\ime_helper\faqiao.exe`。
- 法桥构建信息：模块 `faqiao`，`vcs.revision=2b24f5b85049d781879f4d8325c0d8b3ec2a6575`，
  `vcs.time=2026-12-20T13:02:36Z`，`vcs.modified=true`。
- 法桥配置：`state_interval_ms = 30`；触发键为 `shift`、`ctrl+shift`、`ctrl+space`。
- IPC：`127.0.0.1:41234`，无令牌。
- 实际状态行：

```text
STATE mode=en caps=off width=half punct=en script=unknown scheme=unknown
```

## 3. 法桥问题分析

### 3.1 Caps Lock 一次性闪烁

法桥 `faqiao/internal/imedetect.SnapshotState` 使用：

```text
GetAsyncKeyState(VK_CAPITAL) & 1
```

`GetAsyncKeyState` 的最低有效位是“自上次查询以来是否按下过”的一次性锁存位，并且会被其他
调用方清除；它不是 Caps Lock 的持久开关状态。30 ms 轮询下，按键后的第一帧读到 `1`，下一帧
就回到 `0`。

日志证据：

```text
09:00:56.822  state="STATE mode=zh caps=on width=half punct=cn ..."
09:00:56.858  state="STATE mode=zh caps=off width=half punct=cn ..."
```

间隔约 36 ms；类似序列在 `09:01:03`、`09:06:55`、`09:06:57` 等时刻重复出现。

修复建议：

- 在消息循环线程读取 `GetKeyState(VK_CAPITAL) & 1`；
- 或在低级键盘钩子中维护 Caps Lock 翻转状态，并以 `GetKeyState` 初始化；
- 不使用 `GetAsyncKeyState(VK_CAPITAL) & 1` 作为持久状态。

### 3.2 全角/半角回读延迟

法桥每次轮询执行：

1. `GetGUIThreadInfo` 获取焦点窗口；
2. `GetWindowThreadProcessId` 和 `GetKeyboardLayout` 获取键盘布局；
3. `ImmGetDefaultIMEWnd` 获取默认 IME 窗口；
4. `SendMessageTimeout` 发送 `WM_IME_CONTROL (0x0283)`：
   - `IMC_GETOPENSTATUS (5)`；
   - `IMC_GETCONVERSIONMODE (1)`；
5. 从转换模式中读取：

```text
IME_CMODE_FULLSHAPE (0x0008) -> width=full|half
IME_CMODE_SYMBOL    (0x0400) -> punct=cn|en
```

法桥状态循环每 30 ms 调用一次 `SnapshotState`，完整状态变化后立即广播 `EVENT STATE`；不是
法桥未轮询，也不是 Codex 未重绘。

Windows 对 `IME_CMODE_FULLSHAPE` 的定义只是“全形模式”；搜狗输入法的全角/半角内部开关
不保证同步到 IMM32 兼容转换模式。兼容位常在 Shift 切换中英、焦点变化或输入法上下文刷新后
才回读为新值，因而表现为“只有 Shift 后才全半角变化”。

另外，`SendMessageTimeout` 失败或焦点窗口不支持该消息时，法桥不发送 `unknown`，而是保留
结构体零值，最终上报：

```text
mode=en width=half punct=en
```

这会把读取失败伪装成有效状态。当前只有 `script`、`scheme` 字段会出现 `unknown`。

修复建议：

- 对 TSF 输入法优先读取 `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION`；
- 对搜狗输入法，如果 TSF 状态不完整，恢复状态栏或 UI Automation 状态读取；
- 仅为旧式 IMM32 输入法保留 `WM_IME_CONTROL` 回退；
- 读取失败、超时或不受支持时逐字段发送 `unknown`，不得合成 `en`、`half`、`en`；
- 将全半角、中英文标点快捷键加入触发键列表只用于立即唤醒，不能替代可靠数据源；
- 避免在 30 ms 周期中执行两次最长 500 ms 的同步 `SendMessageTimeout`。

### 3.3 中英文标点映射错误

法桥当前映射为：

```text
IME_CMODE_SYMBOL 置位   -> punct=cn
IME_CMODE_SYMBOL 未置位 -> punct=en
```

Windows 对 `IME_CMODE_SYMBOL` 的正式定义是通用的 “SYMBOL conversion mode”，并未规定
置位等于中文标点、清零等于英文标点。把该位直接当作中英文标点开关没有协议依据；在搜狗
输入法下还可能滞后或与其他符号模式混用。

Codex 收到协议后的显示映射是明确的：

```text
punct=cn -> 。
punct=en -> .
```

因此显示错误来自法桥上报的 `punct`，不是 Codex 把 `cn/en` 解析反了。

修复建议：

- 不使用 `IME_CMODE_SYMBOL` 单独判定中英文标点；
- 对搜狗输入法使用真实状态栏或 TSF 状态源，并逐项实测校准；
- 无法确认时发送 `punct=unknown`，由 Codex 显示未知标志。

## 4. Codex 状态条变更

### 4.1 视觉规则

| 输入法状态 | 整条底边线颜色 | 说明 |
| --- | --- | --- |
| 中文 `mode=zh` | 橙色 `#FF7800` | 中文模式 |
| 英文 `mode=en` | 蓝色 `#0078FF` | 英文模式 |
| Caps Lock `caps=on` | 浅蓝色 `#5A96DC` | 优先级高于中/英 |
| 未知或断开 | 中性灰 `#808080` | 不保留过期状态 |

底边线不额外占用行：

- 普通输入框使用整条底边；
- Vim 等完整边框保留 `└`、`┘`，只将两角之间的横线段绘制为状态线；
- 方括号、彩色方块、`中/英/A` 文字块全部移除。

### 4.2 非颜色标志

| 含义 | 标志 |
| --- | --- |
| 半角 | `半` |
| 全角 | `全` |
| 中文标点 | `。` |
| 英文标点 | `. ` |
| 未知 | `? ` |

两个标志按“全角/半角、标点”顺序，从底边左侧开始排列，不再按 1/4 宽度定位，也不居中：

```text
└─半 。 ──────────────────────────────┘
```

每个标志占两个终端列；标志之间保留一个空格，标志后保留一个过渡空格。标志单元格使用终端
默认前景色和背景色，不继承底边线颜色。

未知处理：

- `mode` 未知：底边线为中性灰；
- `width` 未知：宽度标志显示 `? `；
- `punct` 未知：标点标志显示 `? `；
- 法桥未启动、未收到状态或连接断开：整线中性灰，两个标志均为 `? `。

输入框失焦或输入禁用时不显示状态线。窄终端优先保留整线颜色；空间不足以完整放置两个
标志时隐藏标志，不截断字符。`script`、`scheme` 不显示。

### 4.3 代码实现

- `codex-rs/tui/src/ime_status.rs`
  - `line_color`：中/英/A/未知配色；
  - `width_marker`、`punctuation_marker`：非颜色标志；
  - IPC 连接、重试、解析、快照和主动重绘逻辑保留。
- `codex-rs/tui/src/bottom_pane/chat_composer.rs`
  - `render_ime_status_line`：整条底边线、边框角保留、靠左标志和窄屏退化；
  - 不修改 `ComposerRows` 和 `ComposerLayout`，不增加高度预算。

## 5. 验证结果

- `cargo check --locked -p codex-tui -p codex-cli`：通过。
- `cargo test --locked -p codex-tui --lib ime_status`：9/9 通过。
- 覆盖内容：
  - 状态载荷解析与 `unknown` 字段；
  - 中/英/A 整线配色和 Caps Lock 优先级；
  - `半`/`全` 与 `。`/`.` 标志；
  - 靠左排列、边框角保留、窄屏退化；
  - 失焦和禁用隐藏；
  - 不再出现 `[`、`]` 和旧彩色方块。

## 6. 遗留问题与边界

- 法桥侧修复已完成（2026-12-22，见第 7 节）；Codex 始终如实显示法桥上报值或 `unknown`，
  不通过猜测修正状态。
- 中英文标点当前仍为 `unknown`：独立进程读不到前台线程的 TSF 全局 compartment，皮肤状态栏
  也没有中英文标点指示位；需要新增可信状态源（例如皮肤状态栏加入中英标点指示位）后再校准。
- 全半角在搜狗状态栏可见时由取色获得即时值；状态栏不可见时回退 IMM32 兼容位，搜狗 TSF 下
  仍可能滞后。需在搜狗输入法下按上述条件完成实机验收。
- 本记录的结论不进入规格书正文；规格书只保留 `QINT-IME-001` 的需求和验收条件。

## 7. 法桥侧修复记录（2026-12-22）

法桥仓库 `E:\entrust\IME_Qiao` 提交 `874ffbe`（gitcode `master`），三机部署同版
`faqiao.exe`（MD5 `5DCA816B412BC4AD1DB065403058D5E8`）。

- **Caps Lock**：改用 `GetKeyState(VK_CAPITAL) & 1` 持久翻转态。实机切一次 →
  `STATE caps=on` 持续保持；切回 → `caps=off`（原 `GetAsyncKeyState` 方案实测开启后仍读
  `false`，一次性锁存位不可靠）。
- **unknown 语义**：`ImeState` 改为字符串字段（`mode/width/punct` 可为 `unknown`）。
  `IMC_GETOPENSTATUS` 失败即短路、不再查询 conversion mode；查询失败/超时/不可判定时逐字段
  上报 `unknown`，不再合成 `en`、`half`、`en`。
- **全半角**：优先对搜狗状态栏 `quan_ban` 指示条取色；状态栏不可见时回退 IMM32
  `IME_CMODE_FULLSHAPE`。`env.ini` 仅用于状态栏位置/尺寸，30 s 缓存；取色按 50 ms 节流，
  避免 10 ms 突发轮询反复枚举窗口。
- **中英文标点**：移除 `IME_CMODE_SYMBOL` 到 `punct=cn/en` 的映射，恒上报 `unknown`。
  实证：法桥进程内 `TF_CreateThreadMgr` + `GetGlobalCompartment` 可成功创建，但
  `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION` 的 `GetValue` 返回 `S_FALSE` /
  `VT_EMPTY`（compartment 属于持有输入焦点的线程的 TSM，跨进程读不到）；皮肤状态栏无
  `biaodian` 指示条，因此暂无可靠来源。
- **轮询阻塞与触发键**：状态轮询单次 `SendMessageTimeout` 上限 500 ms → 100 ms；默认触发键
  增加 `ctrl+.`（中英标点切换，仅作立即唤醒），`shift+space` 已在列表中。
- **三机回环验证**（P15 / wkwj / wkpc）：`PING→PONG`，`STATE` 均返回
  `punct=unknown script=unknown scheme=unknown`，`mode/width` 正常。
