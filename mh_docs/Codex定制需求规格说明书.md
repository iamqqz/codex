# Codex 定制需求规格说明书（SRS）

| 项目 | 内容 |
| --- | --- |
| 文档性质 | 需求规格说明书（Software Requirements Specification, SRS），作为冲突移植和重做验收的需求基线 |
| 适用范围 | 长期 `custom/main` 分支、定制发布脚本及随仓库维护的运维工具 |
| 维护目录 | `mh_docs/`。该目录保存项目自行维护的需求与设计文档；上游 `docs/` 属于官方文档，不作为定制需求的权威来源 |
| 当前状态 | 生效 |
| 已核对基线 | 官方 `rust-v0.179.0`；`codex-qqz-0.179.0-qqz5-20261221.zip`（SHA-256 `68C2CBB62E07635DE337D95E958CDBD6E1EC076C508D9EF1419D7C27E7B3F709`），源码提交 `bacb0464bb` |
| 后续基线 | 0.180 及更高版本只有在完成移植、回归验证和包内验收后，才可标为“已核对” |
| 最后核对日期 | 2026-12-22 |

## 1. 文档目的

本文档回答“用户为什么需要这项定制，以及换到新版后怎样才算仍然正确”，不规定必须保留旧代码的
具体结构。文件路径、函数名、提交号和旧实现只用于追溯；上游架构发生变化时，可以按本文档描述的
行为、约束和验收条件重新实现。

本文档是定制行为的权威需求来源。设计说明、调研报告、回归记录和发布说明可以补充背景，但与本
文档冲突时，应先修订本文档并说明理由，再修改代码。

## 2. 移植、冲突与重做原则

每次移植官方新版本时，按以下顺序处理定制修改：

1. 先按功能需求编号核对：新版官方功能是否已经原生满足需求。
2. 官方已经满足时，优先采用官方实现，只补充必要的兼容性验证。
3. 官方结构兼容且补丁仍能完整保留需求时，可以合并或移植原实现。
4. 出现严重冲突、上游重构了相关子系统，或旧实现需要大量逆向适配时，可以放弃旧代码，按本文档
   在官方新结构上重新实现。
5. 重做不能只复现界面或成功路径，必须同时恢复边界条件、失败处理、配置开关、可观测性和验收测试。
6. 每项定制在移植记录中只能处于以下状态之一：`官方已满足`、`适配移植`、`按需求重做`、
   `暂未移植`、`决定退役`。未验证的项目不得标为完成。
7. 只有用户可见行为或约束发生变化时，才修改相应需求；纯实现重构只更新“当前实现线索”，不改变
   需求正文。

重做不是降低要求的捷径。若新版无法保留某条需求，必须明确列出损失、影响和替代方案，不能以
“合并困难”为由静默丢掉功能。

## 3. 编译进定制包的意图

定制包以官方 Windows x64 完整包为基础，当前只重新编译并替换 `bin/codex.exe` 和
`bin/codex-exec-server.exe`。其余音频、命令运行器、沙箱辅助程序和 ripgrep 保持官方基线，除非
未来某项意图明确要求修改并由构建清单记录。

### QINT-WIN-001：Windows 命令输出正确解码

**目的**

中文 Windows 上的命令输出不应因为控制台代码页、传统 Windows 编码或 UTF-16 输出而乱码。

**必须保持的行为**

- 合法的 UTF-8 输出保持原样。
- 非 UTF-8 输出优先按当前 Windows 控制台代码页解码，再使用可靠的检测与回退策略。
- 支持带或不带字节顺序标记的 UTF-16LE 和 UTF-16BE。
- 流式输出被任意分块时，不得拆坏多字节字符或 UTF-16 码元。
- 解码失败时要有稳定、可诊断的替代字符，不得静默截断整个输出。
- 只处理文本输出；不承诺从任意二进制数据中还原正文。

**验收条件**

- 当前控制台代码页、常见传统 Windows 编码、UTF-16 两种字节序和分块边界均有自动化测试。
- Windows 实测能够正常显示中文，覆盖带权限提升沙箱和不带权限提升沙箱的命令路径。

**当前实现线索**

- `codex-rs/protocol/src/exec_output.rs`
- `codex-rs/core/src/unified_exec/`
- `codex-rs/exec-server/src/local_process.rs`

### QINT-WIN-002：权限提升沙箱中的 PowerShell 以 UTF-8 启动

**目的**

权限提升的 Windows 沙箱可能在独立控制台中先于 .NET 初始化输出编码，仅在 PowerShell 脚本内部
修改 `Console.OutputEncoding` 已经太晚。启动环境必须在 PowerShell 读取和初始化控制台之前确定
为 UTF-8。

**必须保持的行为**

- 只见于权限提升的 Windows 沙箱 PowerShell 路径，不修改系统全局代码页。
- 在 PowerShell 初始化控制台前设置代码页为 65001。
- 不加载权限提升沙箱中不合适的用户配置文件。
- 保留原脚本参数、引号和命令元字符，不能因包装命令而改变脚本文本。
- 已编码的 PowerShell 命令不得被重复编码。

**验收条件**

- 覆盖普通命令、`-EncodedCommand`、回退 PowerShell 路径和非权限提升沙箱。
- 在权限提升的 Windows 沙箱中执行中文输出命令，实际控制台代码页为 65001。

**当前实现线索**

- `codex-rs/shell-command/src/powershell.rs`
- `codex-rs/core/src/tools/runtimes/`

### QINT-SHELL-001：显式 Bash 请求不得误投给 WSL

**目的**

Windows 上模型有时会把 PowerShell 语法或 Windows 原生命令错误地标记为 Bash。系统应在执行前
拒绝这种不一致，而不是把它送进 Windows Subsystem for Linux（WSL），产生难以理解的错误或错误
操作。

**必须保持的行为**

- 当 Windows 会话默认 shell 是 PowerShell，而请求显式指定 Bash 时：
  - Windows 可执行文件、盘符路径、相对 Windows 路径、批处理文件和 PowerShell 脚本属于不一致；
  - PowerShell 变量、常见动词命令和管道表达式属于不一致；
  - 返回确定性错误，并提示省略 `shell` 使用默认 PowerShell，或显式选择 PowerShell。
- 真正的 POSIX 命令仍允许显式使用 Bash，不能一刀切禁止 Bash。
- 非 Windows 平台不受此限制。

**验收条件**

- 覆盖 `.exe`、`.cmd`、`.bat`、`.ps1`、盘符和 UNC 路径、PowerShell 语法拒绝。
- 覆盖 `pwd`、`ls`、管道和 POSIX 工具等合法 Bash 命令不被误拒。

**当前实现线索**

- `codex-rs/core/src/tools/handlers/unified_exec.rs`
- `codex-rs/core/src/tools/handlers/unified_exec_tests.rs`

### QINT-VIM-001：Vim 模式与输入法编辑器协同

**目的**

在 Vim Normal 模式使用命令键时不应意外输入中文；回到 Insert 或 Replace 模式时应恢复用户原
先使用的输入法，避免频繁手工切换。

**必须保持的行为**

- 功能默认关闭，只有设置 `CODEX_VIM_IME_SWITCH=1` 或等价的真值才启用。
- 离开 Insert 模式进入 Normal 模式前，记录当前输入法并切换到英文。
- 回到 Insert 模式或 Replace 模式时恢复记录的输入法。
- Insert 与 Replace 之间切换不应重置已记录状态。
- 进入只读转录选择模式时临时切换到英文，退出后恢复进入前的输入法。
- 重复的开始、结束和模式切换请求必须幂等。
- 外部输入法服务不可用时不得阻塞编辑器使用；连接应使用短超时。
- 用户配置的主机、端口和令牌通过环境变量传入；日志不得记录令牌。

**验收条件**

- 覆盖模式状态转换、选择模式进入与退出、重复请求和输入法服务不可用。
- Windows 实测能从中文 Insert 模式进入 Normal 模式输入命令，再返回原输入法。

**当前实现线索**

- `codex-rs/tui/src/vim_ime.rs`
- `codex-rs/tui/src/bottom_pane/textarea.rs`
- `codex-rs/tui/src/transcript_view/`

### QINT-VIM-002：输入框直接显示当前编辑模式

**目的**

用户应在输入框本身看出当前是 Vim Normal、Insert、Replace，还是正在等待第二次 Esc，不应只能
依赖底部提示。

**必须保持的行为**

- 输入框边框显示文字标签，不能只靠颜色区分。
- Normal、Insert、Replace 使用稳定且不同的强调色和终端光标形状。
- 输入框左侧的 `›` 提示符保持无颜色粗体，不随 Vim 模式着色；模式颜色只用于边框标签、
  底部指示和光标形状。
- Insert 和 Replace 标签说明按 Esc 返回 Normal。
- 等待第二次 Esc 时显示 `ESC AGAIN` 及可执行的提示，并使用中性样式。
- 模式提示不得遮挡输入内容、破坏窄终端布局或改变编辑语义。

**验收条件**

- 覆盖三种 Vim 模式、等待第二次 Esc、关闭 Vim 模式、窄终端和快照渲染。
- 颜色之外仍能通过文字和光标形状识别模式，左侧提示符在三种模式下均不使用强调色。

**当前实现线索**

- `codex-rs/tui/src/bottom_pane/chat_composer.rs`
- `codex-rs/tui/src/bottom_pane/textarea.rs`

### QINT-IME-001：输入框底边显示输入法状态线

**目的**

用户输入时不必移开视线即可看到当前有效的输入法状态（中英/大写锁定、全半角、中英标点），
状态线颜色与搜狗皮肤状态栏一致。简繁和全双拼暂不显示；协议中的 `script`、`scheme` 字段
保留，当前恒为 `unknown`。状态由本机法桥（faqiao / ime-qiao）守护进程通过 IPC 提供。

**必须保持的行为**

- 定制版始终启用，不依赖额外开关。连接地址经 `CODEX_IME_HOST`、`CODEX_IME_PORT`
  （默认 `127.0.0.1:41234`）配置，令牌经 `CODEX_IME_TOKEN` 传入；日志不得记录令牌。
- 通过法桥 `SUB` 订阅 `EVENT STATE`，解析
  `STATE mode=… caps=… width=… punct=… script=… scheme=…` 载荷；无法解析或字段为
  `unknown` 时按未知处理，不得阻塞界面。当前仅显示 `mode`、`caps`、`width`、`punct`。
- 输入框聚焦且可输入时，直接使用输入框底边作为状态线，不额外占用行；去掉 `[`、`]`、
  彩色背景块和 `中/英/A` 文字块。
- 整条底边线颜色表示中英和大写锁定：
  - 中文 `mode=zh`：橙色 `#FF7800`；
  - 英文 `mode=en`：蓝色 `#0078FF`；
  - Caps Lock `caps=on`：浅蓝色 `#5A96DC`，优先级高于中/英；
  - 模式未知或法桥无状态：中性灰 `#808080`。
- 全角/半角和中英标点使用不带颜色背景的字符标志，固定从输入框底边左侧开始排列；
  在横线左侧先保留 1 个 `─` 单元格，不再按 1/4 宽度定位，也不居中。
- 两个非颜色标志各占两个终端列：全角/半角为 `全`/`半`，中英文标点为 `。`/`. `，
  未知值为 `? `；标志之间保留 1 个空格，标志后保留 1 个过渡空格再继续绘制底边线。
  标志单元格使用终端默认前景色和背景色，不继承整条底边线的颜色。
- 尚未收到状态、法桥未启动或连接断开时，整条底边线显示中性灰，两个标志均显示 `? `，
  不得隐藏或保留过期状态；部分字段未知时只替换对应标志。
- 输入框使用完整边框时，保留左右边框角 `└`、`┘`，只将两个角之间的横线段绘制为状态线；
  普通输入框使用整条底边。
- 输入框失焦或输入被禁用时不显示状态线。窄终端下优先保留整条底边线颜色；宽度不足以完整
  放置两个标志时隐藏标志，不得截断字符。
- 守护进程不可用、连接断开时不得阻塞编辑器：短超时连接、自动重试；状态或连接变化必须
  主动请求重绘，不依赖键盘输入触发。
- 不改变 `GET`/`SET`/`EVENT MODE` 旧协议与 Vim 输入法同步（QINT-VIM-001）的行为。
- 法桥字段来源或映射错误由法桥侧修复，Codex 不根据猜测修正状态值。

**验收条件**

- 单元测试覆盖 `STATE` 载荷解析（含 `unknown` 字段与畸形输入）、整线颜色、Caps Lock
  优先级、`半`/`全` 与 `。`/`.` 映射、`? ` 未知标志、靠左排列、边框角保留、窄屏退化和
  失焦/禁用隐藏。
- Windows 实测：法桥未启动时显示中性灰线和 `? ` 标志；法桥运行后整条底边线按中英/Caps
  配色更新，非颜色标志靠左显示；切换中英、全半角、中英标点和 Caps Lock 后自动重绘；
  法桥退出后恢复未知显示。
- 法桥协议回环验证：`PING→PONG`、`HELLO→OK ime-qiao 1`、`GET→MODE zh/en`、
  `STATE→STATE …`、`SUB→OK + EVENT MODE + EVENT STATE`、`QUIT→BYE`。

**当前实现线索**

- `codex-rs/tui/src/ime_status.rs`
- `codex-rs/tui/src/bottom_pane/chat_composer.rs`
- `mh_docs/Codex输入法状态条设计说明.md`
- `mh_docs/法桥输入法状态采集问题说明.md`

### QINT-EDITOR-001：Windows 外部编辑器的特殊键可用

**目的**

从 Codex 按 `Ctrl-G` 在 Neovim 等外部控制台编辑器中编辑草稿时，`Backspace`、`Enter` 等特殊键
必须由外部编辑器接收，退出后 Codex 的输入状态必须恢复。

**必须保持的行为**

- 交接前停止 Codex 对控制台输入的竞争，并让外部程序看到原生 Windows 输入记录。
- 不能用“普通字节能输入”代替对特殊键的验证。
- 退出外部编辑器后，Codex 应恢复原有的 Win32 输入上报、虚拟终端输入模式和 framed paste
  状态。
- 交接受阻或失败时不能破坏原会话，后续重试仍需可用。
- 最终退出 Codex 时恢复到 Codex 启动前的控制台模式。

**验收条件**

- 自动化测试必须包含真实控制台子进程读取 `VK_BACK` 和 `VK_RETURN`。
- 支持的环境还要用真实 Neovim 验证普通输入、退格、回车和 `:wq` 保存。
- 原有粘贴、启动选择器和残留 Enter 测试保持通过。

**当前实现线索**

- `codex-rs/tui/src/tui/windows_console.rs`
- `codex-rs/tui/src/tui.rs`
- `codex-rs/tui/src/tui/windows_console_tests.rs`

### QINT-UPDATE-001：更新检查默认不触发安装

**目的**

检查到新版本只应提醒用户。用户直接按 Enter 或 Esc 不得意外运行安装程序。

**必须保持的行为**

- 更新提示默认选中跳过当前更新。
- 只有用户明确选择“立即更新”才执行安装命令。
- 选择“不再提醒”仍需二次明确选择。
- 窗口较小时，默认跳过项和操作提示仍应可见。

**验收条件**

- 覆盖 Enter、Esc、显式向上选择更新、“不再提醒”和小尺寸提示窗口。

**当前实现线索**

- `codex-rs/tui/src/update_prompt.rs`

### QINT-SESSION-001：Agents 总览准确显示本地会话持有者

**目的**

使用 Codex 命令行界面（CLI）时，用户需要知道当前 CLI 实例持有哪些本地会话，以及哪些会话由
另一个 CLI 实例占用。用户不关心对方是桌面应用、编辑器扩展、具体窗口还是远程机器；发生冲突时
只需得到简洁解释，避免同时打开同一会话。

**必须保持的行为**

- 真实持有关系以操作系统文件锁为准；邻近的 JSON 元数据只用于说明持有者。
- 协议和内部持有信息可以继续保存应用名称、版本和连接身份，供跨应用判断与后续扩展使用，但这些
  信息不得出现在 CLI 的 Agents 总览中。
- Agents 总览在独立的持有位置使用单字符标记：
  - 当前 CLI 实例持有会话时显示 `@`。
  - 另一个 CLI 实例持有会话时显示 `×`。
  - 没有界面实例持有时不显示持有标记。
- `@` 和 `×` 各占一个终端列，不得使用依赖终端字体或东亚字符宽度可能不一致的图标，不得与运行
  状态圆点、固定标记或选中箭头共用位置。
- Agents 帮助中明确说明：`@` 表示当前实例已打开，`×` 表示另一个 Codex CLI 实例已占用。
- CLI 界面不得显示持有者的应用名称、版本、设备名称、窗口或标签页名称、进程号，也不得把该应用
  当前前台任务的标题当作持有者名称。
- 第二个连接打开仍在使用的同一本地会话时，应拒绝并报告持有者，而不是继续并行打开。
- 冲突提示使用简洁的 CLI 语义，至少明确说明“此会话已在另一个 Codex CLI 实例中打开。关闭那边
  的会话后再试。”
- 本需求不提供自动激活持有窗口或跳转到其他实例的功能。
- 锁已释放后，陈旧说明不得继续被报告为持有者。
- 打开操作尚未提交时连接断开，锁必须保持到该操作提交或回滚，不能出现中间真空。
- 打开成功、关闭、连接断开和归档等生命周期事件应更新总览与通知。
- 云端会话不需要由本地打开登记表报告持有者。

**验收条件**

- 覆盖 `@`、`×` 和无标记三种展示状态，验证标记为单终端列且不与现有状态图标混用。
- 覆盖帮助图例和冲突提示，验证 CLI 界面不泄漏应用、设备、窗口、进程及前台任务名称。
- 覆盖第二个进程冲突、陈旧元数据、进行中的打开与断开、通知更新和 TUI 展示。
- 命令行界面与桌面应用之间仍不能同时打开同一本地会话。

**当前实现线索**

- `codex-rs/app-server/src/session_open.rs`
- `codex-rs/app-server/src/request_processors/thread_processor.rs`
- `codex-rs/app-server-protocol/src/protocol/v2/thread.rs`
- `codex-rs/tui/src/app/agents_overview_threads.rs`
- `codex-rs/tui/src/app/agent_center/rows.rs`
- `codex-rs/tui/src/app/agent_center/hints.rs`
- `codex-rs/tui/src/app/archived_thread.rs`

截至本次修订，`codex-qqz-0.179.0-qqz4-20261221.zip` 仍显示 `open here` 和
`open in Codex CLI`。当前源码已按本节改为 `@` / `×`，尚需在下一次定制构建中完成包内验收；
不能用旧的 qqz4 发布包宣称已经满足。

### QINT-AGENTS-001：Agents 总览可按当前项目过滤

**目的**

在多个项目的工作会话并列显示时，用户应能快速把 Agents 总览限制到当前项目，并随时恢复全部项目。

**必须保持的行为**

- 标题明确显示 `[This project]` 或 `[All projects]`。
- 点击范围标签能在当前项目与全部项目之间切换。
- 分组、过滤计数和可选行必须使用同一个范围判断，不能出现计数与列表不一致。
- 窗口宽度不足时可以不显示可点击标签，但不得因此误过滤数据。

**验收条件**

- 覆盖点击切换、当前项目范围、全部项目范围、计数和窄窗口。

**当前实现线索**

- `codex-rs/tui/src/app/agent_center/`
- `codex-rs/tui/src/app/agents_overview_grouping.rs`

### QINT-RELEASE-001：定制版本可识别、可追溯

**目的**

安装后应能立即区分官方版本、qqz 定制功能名和定制构建号；发布包也必须能从二进制追溯到源码与
官方基线。

**必须保持的行为**

- 命令行版本输出包含上游版本、稳定功能标识和 qqz 构建号。
- 包版本包含官方基线提交和构建号。
- `BUILD_INFO.txt`、`BUILD_PROVENANCE.json`、包版本和包外 provenance 对同一轮构建保持一致。
- 包内本地修改清单必须覆盖实际交付到包内的全部定制功能，不能只保留早期功能名。
- 文件名可以缩短，但不能丢失可追溯信息。

**验收条件**

- 构建完成后验证二进制版本、包元数据、哈希和源码提交相互一致。
- 发布说明和包内本地修改清单能覆盖本文档中标为“随包交付”的全部生效功能。

**当前实现线索**

- `codex-rs/cli/Cargo.toml`
- `scripts/build-codex-stable-release.ps1`
- `BUILD_INFO.txt` 与 provenance 生成逻辑

## 4. 不编译进定制包的维护意图

下列能力由仓库脚本和文档提供，不进入 Codex ZIP。发布时不能把它们误写成包内修改。

### QINT-RELEASE-002：稳定版本发布与预览隔离

- 定制稳定包只能从长期 `custom/main` 分支构建。
- 构建前要求工作树干净、源码来自对应官方标签、禁止从集成分支发布。
- 发布流程切换官方版本时清除上一版本的 Debug、Release 和发布构建缓存，不把临时目录留在项目内。
- 先发布独立的 `codexp` 预览，不覆盖正式 `codex`。
- 只有明确指定目标主机后才部署到 P15 或 wkpc，并保留备份、部署清单和回退路径。
- 本地预览、远程部署和正式切换必须使用同一份包及哈希。

### QINT-FLEET-001：远程 Codex 路由与服务运行

- Windows 远程路由工具支持 wkpc、wkwj、ct01 和 ct02，并在安全入口可用时优先使用受验证的
  WebSocket Secure（WSS）路径，否则回退到 SSH。
- app-server 服务以目标用户账户运行，不把账户密码写入仓库、日志或知识库。
- 服务配置需要提供用户登录任务回退、健康检查和故障恢复。
- 这些工具的部署与变更不得改变 Codex 定制包内二进制身份。

## 5. 交付范围判断

| 内容 | 是否进入 ZIP | 说明 |
| --- | --- | --- |
| Windows 文本输出解码 | 是 | 编译进 `codex.exe` 和 `codex-exec-server.exe` |
| PowerShell UTF-8 启动 | 是 | 权限提升沙箱执行路径 |
| 显式 Bash 误投防护 | 是 | `unified_exec` 命令后解析 |
| Vim 输入法同步与模式显示 | 是 | TUI |
| Windows 外部编辑器交接 | 是 | TUI 控制台输入管理 |
| 更新提示默认跳过 | 是 | TUI |
| 会话持有者与项目过滤 | 是 | app-server、协议与 TUI |
| 输入法状态线 | 是 | TUI，始终启用 |
| qqz 版本和构建溯源 | 是 | 二进制版本与包元数据 |
| 稳定构建、预览、部署脚本 | 否 | 仓库工具 |
| Codex 远程路由和 app-server 服务配置 | 否 | `mh_tools/codex-fleet/` |

## 6. 冲突移植记录格式

每次移植官方稳定版本时，在对应版本的移植记录中按下表登记，不直接改写本需求规格：

| 需求编号 | 官方是否已满足 | 处理方式 | 新实现位置 | 验证结果 | 备注 |
| --- | --- | --- | --- | --- | --- |
| `QINT-...` | 是/否 | 官方满足、适配移植、按需求重做、暂未移植、退役 | 源码路径或提交 | 测试及实机结果 | 损失或偏差 |

严重冲突下采用“按需求重做”时，移植记录还要写明旧实现为何不适合继续合并，但该理由不改变原有
功能需求。

### 0.179.0 移植结果

| 需求编号 | 官方是否已满足 | 处理方式 | 新实现位置 | 验证结果 | 备注 |
| --- | --- | --- | --- | --- | --- |
| `QINT-WIN-001` | 否 | 适配移植 | `codex-rs/protocol/src/exec_output.rs`、`codex-rs/core/src/unified_exec/` | Windows 输出解码 17/17 通过 | 0.179 流式输出与语法重构已合并 |
| `QINT-WIN-002` | 否 | 适配移植 | `codex-rs/shell-command/src/powershell.rs`、`codex-rs/core/src/tools/runtimes/` | `codex-shell-command` 176/176 通过；权限提升沙箱包装测试通过 | 只修改权限提升沙箱路径 |
| `QINT-SHELL-001` | 否 | 适配移植 | `codex-rs/core/src/tools/handlers/unified_exec.rs` | 显式 Bash 拒绝 2/2、检测用例 1/1 通过 | 即使 Bash 解析回退到 `cmd.exe`，仍按显式 Bash 请求执行拦截 |
| `QINT-VIM-001` | 否 | 适配移植 | `codex-rs/tui/src/vim_ime.rs`、`codex-rs/tui/src/bottom_pane/textarea.rs` | 输入法模式与选择模式恢复 5/5 通过 | 保留默认关闭与短超时约束 |
| `QINT-VIM-002` | 否 | 适配移植 | `codex-rs/tui/src/bottom_pane/chat_composer.rs`、`codex-rs/tui/src/bottom_pane/textarea.rs` | 输入框模式提示、提示符与光标形状 3/3 通过 | 左侧 `›` 固定为无彩色粗体，保留窄终端布局 |
| `QINT-EDITOR-001` | 否 | 适配移植 | `codex-rs/tui/src/tui/windows_console.rs` | Windows 外部编辑器交接 3/3 通过 | 覆盖退格、回车和原生输入模式恢复 |
| `QINT-UPDATE-001` | 否 | 适配移植 | `codex-rs/tui/src/update_prompt.rs` | 默认跳过更新 1/1 通过 | 只有明确选择更新才执行安装 |
| `QINT-SESSION-001` | 否 | 适配移植 | `codex-rs/app-server/src/session_open.rs`、`codex-rs/tui/src/app/agent_center/` | 文件锁与占用者 3/3 通过；`@` / `×` 源码已实现并完成聚焦测试 | qqz5 包已包含 `@` / `×` 新标记，待包内目测验收 |
| `QINT-AGENTS-001` | 否 | 适配移植 | `codex-rs/tui/src/app/agents_overview_view.rs`、`codex-rs/tui/src/app/agent_center/` | 当前项目过滤 1/1 通过 | 保留分组与计数一致性 |
| `QINT-IME-001` | 否 | 新增 | `codex-rs/tui/src/ime_status.rs`、`codex-rs/tui/src/bottom_pane/chat_composer.rs` | `cargo check --locked -p codex-tui -p codex-cli` 通过；`cargo test --locked -p codex-tui --lib ime_status` 9/9 通过；整条底边线配色与靠左非颜色标志已实现 | 法桥状态源问题见《法桥输入法状态采集问题说明》；待法桥修复后实机验收，待下次打包 |
| `QINT-RELEASE-001` | 否 | 适配移植 | `scripts/build-codex-stable-release.ps1`、`scripts/update-codex-stable.ps1` | 包版本、二进制版本、哈希与源码提交一致；ZIP SHA-256 为 `68C2CBB62E07635DE337D95E958CDBD6E1EC076C508D9EF1419D7C27E7B3F709` | 包内本地修改清单已覆盖本表全部随包功能 |
| `QINT-RELEASE-002` | 否 | 适配移植 | `scripts/publish-codex-preview.ps1`、`scripts/update-codex-stable.ps1` | 本地与 wkpc 的 `codexp` 均为 qqz4；两边新终端环境的非预览 `codex` 均保持 0.177.4（qqz2） | ZIP 与 provenance 已上传百度网盘 `/apps/HalvyetHub/codex_qqz` 并回读大小一致 |
| `QINT-FLEET-001` | 否 | 适配移植 | `mh_tools/codex-fleet/` | 既有工具与脚本完整保留；本轮未改服务配置 | 不属于 Codex ZIP |

## 7. 维护规则

- 新增定制功能时，先在本文档增加带稳定编号的需求条目，再实现代码。
- 修改用户可见行为、默认值、安全边界或失败语义时，必须同步修改对应需求。
- 只调整内部结构、文件位置或测试组织时，不修改需求正文，只更新“当前实现线索”和移植记录。
- 退役功能时保留原条目，标记退役日期、原因和替代能力，不直接删除历史。
- 每次正式发布前核对：需求条目、实际代码、测试、包内清单和发布说明必须相互对应。
- 新版本完成移植后，只有在目标测试通过并生成、检查实际预览包后，才能更新本文档的“已核对基线”。

## 8. 修订记录

| 日期 | 修订 |
| --- | --- |
| 2026-12-19 | 合入 177.4 新特性：Vim 输入提示符固定为无彩色粗体；重建并发布 `qqz.2` 到本地、wkpc 与云盘 |
| 2026-12-19 | 修正预览命令 PATH 隔离：只暴露专用 `codexp.exe`，避免预览包中的 `codex.exe` 遮蔽正式版；本地与 wkpc 已迁移验证 |
| 2026-12-19 | 完成 0.179.0 移植、自动化与预览包验收；记录 12 项意图结果并更新已核对基线 |
| 2026-12-19 | 建立需求基线；汇总 0.172 至 0.178 累积定制，明确按需求重做优先于机械保留旧实现 |
| 2026-12-20 | 新增 QINT-IME-001：输入框下方输入法四维状态色块，对接法桥 STATE 协议；代码与需求条目同批提交，待 wkwj 编译调测 |
| 2026-12-20 | 文档更名：`Codex定制功能设计意图.md` → `Codex定制需求规格说明书.md`，对齐软件工程标准文档名（SRS）；QINT 编号作为稳定标识保持不变 |
| 2026-12-21 | QINT-IME-001 通过 wkwj 编译调测（5/5）；打包 `codex-qqz-0.179.0-qqz3-20261220.zip`（功能标识 `elevatedutf8-bashguard-vimime-imestatus`），三机发布 codexp 预览并验证版本 |
| 2026-12-21 | QINT-IME-001 按最终设计改为始终启用、独立状态行、固定两列状态位与断线占位；IME 专项 9/9 通过；打包 `codex-qqz-0.179.0-qqz4-20261221.zip`（SHA-256 `47C1E59E6ACEB097470AAA5B4809ABAF29BB82F861DE7B73CFF5B8E3C70092D4`），发布本地与 wkpc 预览并上传网盘 |
| 2026-12-21 | QINT-IME-001 调整到输入框底边 1/4 宽度处，显示 `中/英/A`、`半/角`、`。/.` 三格；`script`、`scheme` 保留但不显示；IME 专项 10/10 通过；打包 `codex-qqz-0.179.0-qqz5-20261221.zip`（SHA-256 `68C2CBB62E07635DE337D95E958CDBD6E1EC076C508D9EF1419D7C27E7B3F709`）并发布本地预览 |
| 2026-12-22 | QINT-IME-001 重做为整条底边线配色表示中/英/A，全半角与中英文标点改为靠左的非颜色字符；新增 `Codex输入法状态条设计说明.md` 和 `法桥输入法状态采集问题说明.md`；IME 专项 9/9 通过，法桥问题仅记录不修改 |
