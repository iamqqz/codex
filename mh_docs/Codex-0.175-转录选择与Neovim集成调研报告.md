# Codex 0.175 转录选择与 Neovim 集成调研报告

| 项目            | 内容                                                                                    |
| --------------- | --------------------------------------------------------------------------------------- |
| 调研日期        | 2026-12-11                                                                              |
| 最近更新        | 2026-12-12                                                                              |
| 仓库            | `E:\github\codex_qqz`                                                                   |
| 调研时分支      | `custom/stable-0.175.0`                                                                 |
| 调研时提交      | `fedaad4d0188af58fd57e88b8a7e6b53dc55959f`                                              |
| 官方 0.175 标签 | `rust-v0.175.0`，提交 `e238de1bcd1053af0d24da373a37391f5dd4df63`                        |
| 调研目标        | 明确 `Start Selection` 的模式、Vim 移动与选择能力、社区现状、最小侵入方案和后续合并风险 |

## 1. 结论摘要

- `Start Selection` 进入的是转录区只读选择模式 `SelectMode`，不是 Neovim，也不是完整 Vim 模式。
- Codex 0.174 和官方 0.175 均只提供有限的 Vim 风格移动与选择，不具备 `f/F/t/T`、Flash 标签跳转和完整 operator-pending 体系。
- 社区最接近“几乎完整 LazyVim 操作”的方案是把 Codex 会话接入原生 Neovim 缓冲区，代表项目是 `agentic.nvim`。
- 从长期合并官方代码的角度，侵入最小的是独立 Neovim 插件；如果必须保留 Codex TUI，则第二选择是把当前转录快照交给真实 Neovim，并隔离为新模块。
- 在现有 `SelectMode` 内实现完整 Vim 会持续修改官方高频变化的热点文件，不建议作为长期主线。
- 官方 0.175 仍默认选中 `Update now`；当前定制分支默认选中 `Skip`，后续合并必须保留这一差异。

## 2. 版本拉取与仓库状态

### 2.1 拉取结果

- 当前分支跟踪的 `p15-source` 远端连接超时，未能直接拉取该分支。
- 已从 `upstream` 拉取官方 `rust-v0.174.0` 和 `rust-v0.175.0` 标签。
- 当前仓库是浅克隆，无法计算定制分支与官方标签的共同祖先。
- 拉取标签后工作区未出现新的源码改动；`AGENTS.md` 原本即为未跟踪文件。

### 2.2 当前定制分支与官方 0.175 的差异

当前分支并非官方 0.175 标签的原样副本。`HEAD` 与官方 0.175 树共有 42 个文件不同，当前分支相对官方标签约增加 3133 行、删除 404 行。

主要定制差异包括：

- 更新提示默认选中 `Skip`。
- 新增 `codex-rs/tui/src/vim_ime.rs`，用于 Vim 输入法（IME）同步。
- Vim Normal、Insert、Replace 模式使用不同光标形状和提示符颜色。
- 新增稳定版构建、发布和部署脚本。
- 部分统一执行、PowerShell 和协议实现与官方标签不同。

由于当前仓库是浅克隆，正式合并前需要补拉共同历史，不能仅凭树差异判断提交关系。

### 2.3 后续仓库状态核验（2026-12-12）

- 当前工作目录已迁移到 `D:\github\codex_qqz`。
- 已执行 `git fetch --unshallow origin` 补齐仓库历史。上文“当前仓库是浅克隆，
  无法计算共同祖先”的限制已经解除。
- 已获取官方 `rust-v0.177.3` 标签，对应提交
  `58a34cdec07973026e933ce8ee6d436df11d22b9`。
- `p15-source` 远端在本次复核时仍然连接超时。
- 本次只补充事实和后续状态，不改变原报告关于转录选择模式与 Neovim
  集成方案的分析结论。

## 3. 官方 0.175 要点

官方 0.175 的主要变化包括：

- 支持 `codex exec --cloud`、Cloud 线程恢复和 JSON 流式输出。
- `/diff` 覆盖整个工作树，包括已暂存、未暂存和未跟踪文件。
- 新增 `tui.max_conversation_width`，允许限制宽终端中的会话宽度。
- 支持 Unicode 快捷键和更完整的快捷键说明。
- 在 `/status` 显示自定义模型供应商报告的费率限制。
- Agent Plugin 可在 `plugin.json` 中声明 hooks。
- 删除旧的 `codex cloud` 和 `codex apply` 命令。
- 修复 Windows、WSL 图片处理、非 ASCII 键盘布局和终端颜色刷新等问题。

从 0.174 到 0.175 共涉及约 1211 个文件，属于较大的版本更新。

与本项目重点直接相关的结论是：

- 官方 0.174 到 0.175 未实质修改 `transcript_view/select_mode.rs`。
- 转录选择没有新增 Flash、`f/F/t/T` 或完整 Vim 操作。
- 0.175 新增的 Unicode 快捷键能力可以继续使用，但不能解决缺少完整 Vim 命令解析器的问题。

### 3.1 Windows `Ctrl-G` 外部编辑器输入回归

后续核验发现，`0.175` 引入的 Windows bracketed paste 改动还会影响
`Ctrl-G` 外部编辑器：

- `0.174` 中 `Ctrl-G` 打开 Neovim 后，`Backspace` 和 `Enter` 正常；
- `0.175` 及后续版本中，普通可见字符可以输入，但 `Backspace` 和 `Enter`
  可能无反应；
- 直接启动同一个 Neovim 时正常。

该问题与转录选择模式不是同一功能，但属于 `0.175` 的 Windows 输入路径回归。
详细复现、版本边界和根因候选见
[Codex-0.175-Ctrl-G外部编辑器特殊键输入回归记录](Codex-0.175-Ctrl-G外部编辑器特殊键输入回归记录.md)。

## 4. `Start Selection` 的实际模式

实现位于 [select_mode.rs](../codex-rs/tui/src/transcript_view/select_mode.rs)。

该模式具有以下特征：

- 在现有转录视图上移动一个逻辑光标，不创建新屏幕或新编辑器。
- 使用 `Mark`、`Anchor` 和显示位置记录固定端、活动端与选择范围。
- 对已渲染的历史单元快照进行操作，不等同于编辑文件或文本缓冲区。
- `vim_ime::start_selection()` 只用于可选的输入法切换，不负责启动 Vim。
- 模式退出后返回转录浏览状态。

### 4.1 已有能力

- 方向键和 `h/j/k/l`。
- `w/b/e`、`0/$`、`gg/G`。
- `Ctrl+b/f/u/d` 和翻页键。
- `v`、`V`、`o`。
- `/` 搜索和 `n/N`。
- `y` 或复制快捷键。
- Markdown 块、表格和代码结构的专用选择能力。

### 4.2 尚缺能力

- `f/F/t/T` 及重复查找 `;/,`。
- Flash 风格 `s` 和标签跳转。
- 数字计数、operator-pending、完整 text object。
- marks、jump list、宏和命令行。
- 完整 Normal、Visual、Visual Line、Visual Block 状态模型。
- 转录区行号和 Vim 折叠。

输入框的 Vim 模式已经实现 `f/F/t/T`，见 [vim_commands.rs](../codex-rs/tui/src/bottom_pane/textarea/vim_commands.rs)，但该实现与可编辑 `TextArea` 强耦合，不能直接复用于只读转录选择。

## 5. 社区现状

### 5.1 `agentic.nvim`

仓库：<https://github.com/carlos-algms/agentic.nvim>

- 将 AI 会话渲染为原生 Neovim 缓冲区。
- 通过 Codex 的 Agent Client Protocol (ACP) 适配器连接 Codex。
- 原生缓冲区有机会直接继承 `f/F/t/T`、Visual、计数、marks、寄存器及 Flash 插件能力。
- 已实现工具调用输出折叠，并允许配置聊天窗口行号。
- 是当前最接近“完整 Vim 体验”的社区路线。

仍需实际验收 `s`/Flash 在该插件专用缓冲区中的行为。该方案不是对 `Start Selection` 的补丁，而是改变会话宿主。

### 5.2 `codex-transcript-folding`

仓库：<https://github.com/wdxhr3/codex-transcript-folding>

- 直接修改 Codex TUI 的消息折叠原型。
- 支持按消息折叠、全部折叠、全部展开和按线程持久化。
- 只解决折叠，不解决 Vim 光标移动与选择。
- 基于 2026-07-15 的旧版 Codex，移植到当前版本需要额外适配。

### 5.3 其他 Neovim 集成

仓库：<https://github.com/johnseth97/codex.nvim>

- 主要把 Codex 作为 Neovim 终端窗口运行。
- Codex 仍自行处理输入和渲染，不能获得完整 Vim 转录移动能力。
- `use_buffer=true` 只是捕获标准输出，不能替代完整交互式缓冲区。

### 5.4 官方动态

- 上游议题 `#30865` 已实现转录中的 `v/V/y`。
- 上游议题 `#65513` 仍在讨论 viewport 行滚动。
- 未发现官方 Flash 或完整 Vim 移动实现。

## 6. 方案比较与合并风险

| 方案                            | 对官方代码的侵入                   | 合并难度 | 结论                           |
| ------------------------------- | ---------------------------------- | -------- | ------------------------------ |
| 独立 Neovim 插件，通过 ACP 接入 | 无                                 | 最低     | 最利于长期跟随后续官方版本     |
| 将转录快照交给真实 Neovim       | 新模块和少量接入点                 | 低到中   | TUI 内体验与可合并性的折中     |
| 只给现有选择模式增加少量动作    | 修改 `select_mode`、`motion`、测试 | 中到高   | 每次官方调整选择逻辑均可能冲突 |
| 在 TUI 内实现完整 Vim 引擎      | 选择、渲染、搜索、复制和输入路由   | 高       | 相当于长期维护独立 Vim 分支    |
| 嵌入 Neovim                     | 终端生命周期、输入、渲染和 RPC     | 极高     | 不建议                         |

官方 TUI 和转录选择仍在持续演进。当前已经出现过鼠标选择、搜索集成、Markdown 结构、表格和滚动交互等改动。在这些热点文件中加入完整命令解析器，冲突风险远高于新增独立模块。

## 7. 侵入最小的方案

### 7.1 首选

优先验证 `agentic.nvim` 或同类 Neovim 插件路线，不修改 Codex 的 Rust 代码。

优点是：

- 官方代码合并冲突接近于零。
- 直接使用真实 Neovim 和 LazyVim 配置。
- Flash、折行、折叠和行号均可由 Neovim 处理。

代价是用户工作流从 Codex TUI 转为 Neovim 内的 Codex 会话。

### 7.2 必须留在 Codex TUI 时

增加“把当前转录快照交给 Neovim”的功能，但保持现有选择算法不变。

建议边界：

1. 新建独立 `transcript_editor` 模块，负责生成临时文件。
2. 在 `SelectMode` 增加 `OpenInEditor` 动作。
3. 复用现有 [external_editor.rs](../codex-rs/tui/src/external_editor.rs) 的终端挂起、编辑器和恢复流程。
4. 不修改 Provider、会话模型、Agent、存储格式和选择核心模型。
5. 第一阶段只要求打开只读快照，允许用户通过 Neovim 复制内容，不要求实时同步或结果回写。

该方案的主要局限是转录为快照，打开后不会实时更新。

### 7.3 不建议

- 在 `select_mode.rs` 中重建完整 Vim。
- 把 Neovim 作为内嵌组件接入 Ratatui。
- 为读取模式实现编辑型 `d/c/p` 语义。

## 8. 启动更新检查

### 8.1 版本行为

- 官方 0.174 默认选中 `Update now`。
- 官方 0.175 仍默认选中 `Update now`。
- 当前定制分支已将默认值改为 `Skip`，Enter 不会运行安装器。

当前实现位于 [update_prompt.rs](../codex-rs/tui/src/update_prompt.rs)，并包含 `update_prompt_enter_skips_by_default` 回归测试。

### 8.2 合并风险

官方 0.175 的 `update_prompt.rs` 在 0.174 基础上增加了 Unicode 快捷键归一化，但仍保留默认 `Update now`。

后续合并时如果直接采用官方文件，会丢失“默认 Skip”的定制行为。推荐处理方式：

- 保留本地默认值和测试差异。
- 只接受官方的按键归一化及后续修复。
- 合并后运行更新提示相关测试和快照测试。

## 9. 本机开发与编译环境

### 9.1 已安装并验证

- Rust 1.99.1。
- `just` 1.59.0。
- `cargo-nextest` 0.9.152。
- DotSlash 0.5.7。
- Bazel 9.3.3。
- pnpm 10.34.5。
- Node.js 24.22.3。
- Neovim 0.12.5。

### 9.2 已完成验证

- `pnpm install --frozen-lockfile` 成功。
- TypeScript SDK 构建成功。
- `pnpm run format` 检查通过。
- `cargo build --locked -p codex-cli` 成功。
- 本地二进制 `target/debug/codex.exe --version` 输出：

```text
codex-cli 0.175.0-elevatedutf8-bashguard-vimime.qqz.1
```

### 9.3 Windows 环境限制

- 当前会话没有管理员权限，未安装 Microsoft Visual C++ (MSVC) Build Tools。
- MSVC 链路缺少 `link.exe` 和 `rc.exe`。
- 本机构建使用 GNU Windows 工具链和短 `CARGO_HOME`，避开 `rusty_v8` 子模块的超长路径。
- 使用本地资源编译器包装程序把 `windres` 适配为构建脚本期望的 `rc.exe` 接口。

本次可用构建命令：

```powershell
$env:CARGO_HOME='E:\c'
$env:RUSTUP_TOOLCHAIN='1.99.1-x86_64-pc-windows-gnu'
$env:RC_PATH='E:\c\tools\rc.exe'
cargo build --locked -p codex-cli
```

该方式适合本机开发验证，不代表 MSVC 发布链路已经通过。正式发布和 Bazel 验证仍建议在有管理员权限时安装 Visual Studio Build Tools 的 `VC.Tools.x86.x64` 组件。

后续核验（2026-12-12）：本机已经具备 Visual Studio Professional 2026 的
MSVC 工具链，并使用 Rust `1.99.1-x86_64-pc-windows-msvc` 成功完成定制版
`0.177.0` 的 `release` 构建。上述“没有管理员权限、未安装 MSVC Build Tools、
使用 GNU 工具链”的内容只描述 `0.175` 调研当时的环境，不代表当前发布环境。

### 9.4 未完成事项

首次构建 `codex-tui` 测试目标时，链接阶段会生成超大测试二进制，本轮未等待完整测试链接和运行结束。合并前应重新执行定向测试和完整 CI。

## 10. 建议的后续顺序

1. 先对 `agentic.nvim` 做实际验收，重点验证 `s`/Flash、`f/F/t/T`、Visual 选择和行号配置。
2. 如果必须留在 Codex TUI，先实现转录快照交给 Neovim，不修改现有选择算法。
3. 保留“更新提示默认 Skip”的本地差异，并在后续合并中单独复核。
4. 补拉完整 Git 历史，确认当前定制分支与官方 0.175 的共同祖先后再执行正式合并。
   本项已于 2026-12-12 完成历史补拉。
5. 只有在快照方案无法满足交互要求时，才评估 TUI 内只读 Vim 引擎。
