# Codex 0.175 `Ctrl-G` 外部编辑器特殊键输入回归记录

| 项目 | 内容 |
| --- | --- |
| 记录日期 | 2026-12-12 |
| 适用平台 | Windows 11、Windows Terminal、原生 Windows（非 WSL） |
| 回归版本 | Codex `0.175` 及后续定制版本 |
| 正常版本 | Codex `0.174` |
| 当前状态 | 已修复并打包为 `qqz.2`（2026-12-14） |
| 最新分析版本 | 官方 `rust-v0.177.4` |
| 相关上游提交 | `779a54fd26c6f6d9d21dd6642d5b2b08f040df5d`，对应拉取请求 `#65367` |

## 1. 问题现象

在 Codex TUI 中按 `Ctrl-G` 使用 `$VISUAL` 或 `$EDITOR` 打开 Neovim 时：

- Neovim 能正常启动并显示 Codex 提供的临时 Markdown 草稿；
- 普通可见字符可以输入；
- `Backspace` 和 `Enter` 不生效；
- 从普通终端直接启动同一个 Neovim 时，上述按键工作正常。

当前本机环境：

```text
VISUAL=nvim
EDITOR=nvim
NVIM v0.12.5
```

用户确认该问题由定制版本 `0.175` 引入，回退到 `0.174` 后正常。

## 2. 版本边界

官方 `0.177.1`、`0.177.2`、`0.177.3`、`0.177.4` 均未修复该问题：

- `0.177.1` 的改动集中在内联音频上下文 Token 估算、安全缓冲界面和 Linux musl 兼容性；
- `0.177.2` 只有 Git 标签，没有正式 GitHub Release，也没有 npm 安装版本；
- `0.177.3` 的官方改动集中在 GPT-6.3 Astra 模型目录以及 Amazon Bedrock、Google Vertex AI 能力隐藏。
- `0.177.4` 的功能改动只有 `#67501 Stop inheriting the source turn’s access program for composer predictions`，没有修改 Windows 控制台输入或外部编辑器交接。

本地已获取 `rust-v0.177.3`，对应提交：

```text
58a34cdec07973026e933ce8ee6d436df11d22b9
```

## 3. 回归来源

`0.174` 到 `0.175` 的 Windows TUI 输入路径发生了较大变化。其中上游提交
`779a54fd26`（`#65367 Enable bracketed paste in the Windows TUI`）引入了：

- 私有模式 `?9001` 的 Win32 键盘上报；
- `ENABLE_VIRTUAL_TERMINAL_INPUT`；
- 持久事件读取器；
- 外部编辑器交接前的输入边界等待；
- 返回 Codex 后重新协商输入模式。

相关代码：

- `codex-rs/tui/src/tui/windows_console.rs`
- `codex-rs/tui/src/tui/event_stream.rs`
- `codex-rs/tui/src/tui.rs`
- `codex-rs/tui/src/app/input.rs`

`rust-v0.175.0` 到 `rust-v0.177.3` 仍保留了该输入路径。后续改动主要补充了
启动选择器交接、输入保留和 Picker 模式处理，没有针对真实 Neovim 子进程的
`Backspace`、`Enter` 输入验证。

## 4. 现有测试缺口

Windows 回归测试
`codex-rs/tui/src/tui/windows_console_tests.rs` 中的
`editor_handoff_preserves_partial_paste_and_discards_queued_enter`
覆盖了：

- 未完成粘贴不能进入编辑器；
- 已排队的 `Enter` 不能提交编辑后的草稿；
- 返回 Codex 后普通字符仍然可用。

它没有覆盖：

- 启动真实控制台子进程；
- 由子进程读取 `Backspace`、`Enter`；
- 确认父进程不会继续消费控制台输入；
- 确认子进程看到的 Win32 input mode 与 Codex 启动前一致。

因此现有测试通过不能证明真实 Neovim 输入正常。

## 5. 根因候选

### 5.1 Win32 input mode 交接不匹配

Windows Terminal 在 `?9001` 模式下会把按键编码为 Win32 按键记录。普通字符
通常携带有效 Unicode 字符码，而 `Backspace`、`Enter` 可能依赖虚拟键码。
如果 Neovim 启动时该模式已经开启，且其终端初始化没有按预期接管或关闭该模式，
就可能出现“可见字符能输入，特殊键无反应”。

### 5.2 父进程仍持有控制台输入读取

Windows 控制台输入由同一控制台中的进程竞争读取。若 Codex 暂停事件监听后，
底层 Crossterm 读取线程仍未完全退出，父进程可能先取走按键记录。

另一个项目中的同类问题 `ccch1mneyyy/dsh-TUI#2074` 记录了 Windows 下
`Ctrl+G` 打开 Neovim 时父进程原生读取与控制台子进程争用输入的问题，可作为
排查方向，但该问题的现象是全部按键失效，不能直接视为本问题的同一 issue。

### 5.3 自定义 Vim/IME 同步不是主要嫌疑

定制版本新增了 `codex-rs/tui/src/vim_ime.rs`，本机也设置了：

```text
CODEX_VIM_IME_SWITCH=1
```

但该模块只在 Composer 的 Insert、Normal、Replace 和选择模式之间切换输入法，
没有接入 `launch_external_editor`、`with_restored` 或 Windows 控制台输入路径。
它不能直接解释 `Backspace`、`Enter` 的丢失。

## 6. 后续验证方案

1. 在 Windows 私有控制台中启动真实子进程，由子进程持有 `CONIN$`。
2. 父进程进入外部编辑器交接状态后，向控制台注入 `Backspace` 和 `Enter`。
3. 子进程记录收到的原始输入和 Win32 input mode。
4. 对比 `0.174`、`0.175`、`0.177.3` 的控制台输入模式及父进程读取状态。
5. 分别验证：
   - 关闭 `?9001` 后启动 Neovim；
   - 完全不启用 framed paste；
   - Codex 事件读取线程彻底停止后再启动 Neovim；
   - 使用 `CREATE_NEW_CONSOLE` 启动 Neovim 作为对照。

在真实 Neovim 子进程能够稳定接收 `Backspace` 和 `Enter` 之前，不应再将此问题
标记为已修复。

## 7. 本地修复与验证

修复位于 Windows 控制台输入会话管理：

- 启动外部编辑器前，不再把 Codex 启动前的继承状态直接交给编辑器；统一关闭
  `?9001`、清除 `ENABLE_VIRTUAL_TERMINAL_INPUT`，让 Neovim 接收原生 Win32
  输入记录。
- 被交接的原始输入会话不会丢失；外部编辑器退出后，Codex 将原始终端状态合并
  到新会话，最终退出 Codex 时仍能恢复到启动前的 VT 输入状态。
- 如果交接受阻或失败，原会话会重新压回状态栈，不会破坏后续重试。

新增的 Windows 回归测试：

- `editor_handoff_forces_native_input_mode_for_inherited_vt_console`：验证即使
  Codex 启动前已启用 VT 输入，外部编辑器仍只看到原生输入记录模式。
- `editor_handoff_child_reads_backspace_and_enter`：验证真实控制台子进程收到
  `VK_BACK` 和 `VK_RETURN`，父进程没有继续消费输入。
- `editor_handoff_accepts_real_nvim_special_keys`：使用 Neovim `0.12.5` 完成
  普通输入、退格、回车和 `:wq`，验证保存内容为 `a\ncd\n`。

验证结果：Windows 控制台测试组 `11/11` 通过，其中原有点击、粘贴、启动选择
器和残留 Enter 测试均保持通过。

发布包：

```text
dist/codex-qqz-stable-0.177.0-bc9a4ef2-elevatedutf8-bashguard-vimime-qqz2-20261214-full.zip
SHA-256 3032B425444AD60DB04E8E1CD7B5CFE5DC13673BCB82DB9EACF7ABEE96CD27D2
```

包内 `codex.exe` 版本为
`codex-cli 0.177.0-elevatedutf8-bashguard-vimime.qqz.2`，来源提交
`b0c974e7cebe8beeb9e0a0a593ca9c8dfb0183eb`。
