# Codex 在简体中文 Windows 上间歇性乱码问题分析

核对日期：2026-11-29

分析基线：

- 操作系统：Windows 10/11，简体中文区域，ACP/OEM/控制台代码页为 936。
- 终端：Windows Terminal。
- Shell：PowerShell 7、Windows PowerShell 5.1、CMD。
- 本机 Codex CLI：0.171.0。
- 上游最新稳定版：0.172.0。
- 本文源码审计基线：`main@8b2a4a40a9fd10b7371ceaaf4d9b3d2cdcdef4df`。

## 结论

这是 Codex `exec_command` / unified-exec 输出管线的实现缺陷，不是 Windows 10/11、Windows Terminal、简体中文代码页或模型中文能力的正常限制。

问题至少包含三个独立层面：

1. 无 TTY 的普通 pipe 路径会把 CP936 字节直接当成 UTF-8。
2. 合法 UTF-8 输出按任意字节块流式传输时，可能在多字节字符中间切开，并逐块做有损解码。
3. 输出超过缓冲区上限时，头尾截断可能在 UTF-8 字符中间发生；随后编码猜测可能误判整个缓冲区。

因此，`chcp 65001`、`PYTHONUTF8`、`tty=true` 或 PreToolUse hook 只能减少某一类触发条件，无法关闭全部有损路径。

## 已核实的本机现象

2026-11-28 在本机取得以下结果：

- `GetACP()`、`GetOEMCP()`、`GetConsoleOutputCP()` 均为 936。
- Codex 0.171.0 的 `exec_command` 默认使用 `tty=false`，stdin/stdout/stderr 均不是终端。
- 同一 PowerShell 中文输出在 `tty=false` 下出现 GBK/UTF-8 交叉乱码，在 `tty=true` 下测试正常。
- Python 显式输出“中文”为 UTF-8 字节 `e4 b8 ad e6 96 87`。
- pwsh、Windows PowerShell 和 cmd 在普通管道中可输出 GBK 字节 `d6 d0 ce c4`。
- `PYTHONUTF8=1` 和 `PYTHONIOENCODING=utf-8` 只覆盖 Python 标准流，不能覆盖 PowerShell、CMD 或任意原生程序。

本机过程记录见：

- `E:\config_and_data\myp15\系统与维护\维护与故障记录.md`
- `E:\config_and_data\myp15\AGENTS.md`
- `E:\config_and_data\myp15\系统与维护\Codex接入DeepSeek.md`

## 执行路径

Codex 当前有两种命令执行路径：

```text
Windows 子进程
├─ tty=true  -> ConPTY -> 终端字节流
└─ tty=false/省略
   -> 普通 stdout/stderr pipe
   -> 8 KiB 原始字节块
   -> 有损字符串转换或整缓冲区编码猜测
   -> 结构化事件 / 模型上下文 / TUI
```

`tty=false` 不是异常配置，而是工具的正常默认路径。工具 schema 明确写着：

> True allocates a PTY for the command; false or omitted uses plain pipes.

来源：`codex-rs/core/src/tools/handlers/shell_spec.rs:28-32`。

## 源码证据

### 1. 普通 pipe 按 8 KiB 原始字节读取

`codex-rs/utils/pty/src/pipe.rs:107-119` 的 `read_output_stream` 使用普通 pipe，并以任意读取边界提交 `Vec<u8>`：

```rust
let mut buf = vec![0u8; 8_192];
loop {
    match reader.read(&mut buf).await {
        Ok(0) => break,
        Ok(n) => {
            let _ = output_tx.send(buf[..n].to_vec()).await;
        }
        // ...
    }
}
```

这里没有 UTF-8 增量解码，也没有跨块保留不完整的多字节序列。

### 2. 事件层逐块有损解码

`codex-rs/app-server-protocol/src/protocol/event_mapping.rs:448-457` 对每个原始字节块单独执行：

```rust
let delta =
    String::from_utf8_lossy(&exec_command_output_delta_event.chunk).to_string();
```

即使生产者输出的是完全合法的 UTF-8，只要一个汉字被切到两个块中，也会发生不可逆损坏：

```text
“中” = E4 B8 AD

块 1：E4
块 2：B8 AD

分别按 UTF-8 解码
-> U+FFFD + U+FFFD
```

这类损坏在短输出、ASCII、刚好没有跨块时不会出现，因此表现为“时不时乱码”。

### 3. unified-exec 最终缓冲同样直接做有损解码

`codex-rs/core/src/unified_exec/output.rs:25-31` 将 `HeadTailBuffer` 转成字符串时使用：

```rust
text: String::from_utf8_lossy(
    &buffer.to_bytes_with_omission_marker()
).into_owned(),
```

如果 head 或 tail 的边界位于多字节字符中间，转换后会产生替换字符。

### 4. 字节截断可能破坏整段编码判断

`codex-rs/utils/head-tail-buffer/src/lib.rs:102-119` 直接拼接原始 head、省略标记和 tail，边界不对齐 Unicode 字符。

`codex-rs/protocol/src/exec_output.rs:63-74` 的 `bytes_to_string_smart` 先尝试严格 UTF-8；失败后会对整个字节缓冲区做 `chardetng` 编码检测：

```rust
if let Ok(utf8_str) = std::str::from_utf8(bytes) {
    return utf8_str.to_owned();
}

let encoding = detect_encoding(bytes);
decode_bytes(bytes, encoding)
```

如果截断只留下一个 UTF-8 字符的前 1–3 个字节，整个本来是 UTF-8 的缓冲区也可能被猜成其他编码，造成大范围乱码，而不只是一个 `�`。

### 5. stdout/stderr 聚合也不能消除边界问题

`codex-rs/core/src/exec.rs` 中的读取循环先产生原始输出 delta，再将数据追加到有上限的聚合缓冲区。即使最后聚合结果能重新解码，已经有损的事件块也无法恢复。

## 为什么其他 TUI Agent 通常正常

“TUI 正常”只能证明它的终端显示路径正常，不能证明 Windows 的所有编码边界都消失了。常见实现至少采用以下一种策略：

1. 所有命令统一在 PTY/ConPTY 中运行，让子进程按终端程序的方式输出 Unicode。
2. 保留原始字节流，由终端渲染器直接消费，不先转成 Rust `String`。
3. 使用有状态的增量解码器，跨块保留 1–4 个不完整字节。
4. 在 Windows 读取 ACP/OEM/控制台代码页，使用 GBK/GB18030 等本地代码页回退。
5. 截断已经解码的文本，或至少在 Unicode 字符边界截断。

Codex 的特殊之处是：命令输出不仅进入 TUI，还要经过结构化事件、模型上下文、缓冲上限和截断层。任何一层先发生有损转换，后面的层都无法恢复原文。

## 为什么现有规避方法不彻底

| 方法 | 解决的问题 | 不能解决的问题 |
| --- | --- | --- |
| `chcp 65001` | 让当前 shell 和部分子进程输出 UTF-8 | 无法阻止 UTF-8 被 8 KiB 边界切开；无法覆盖所有子进程 |
| `tty=true` | 绕过普通 pipe，改走 ConPTY | 某些流式事件和截断路径仍按字节处理；不是所有调用都走该参数 |
| `PYTHONUTF8=1` | Python 重定向标准流使用 UTF-8 | PowerShell、CMD 和任意原生程序不受控 |
| `PYTHONIOENCODING=utf-8` | Python 输入输出编码 | 同上，只覆盖 Python |
| PreToolUse hook 改写参数 | 可自动加 `tty`、`chcp` 或环境变量 | 不能修改 Codex 内部解码器；不能保证所有执行路径都经过 hook |
| `Get-Content -Encoding UTF8` | 修正 PowerShell 5.1 文件读取默认值 | 不能修正命令 stdout 的传输和截断 |
| 重新编码乱码文本 | 极少数无损单字节映射可能可逆 | U+FFFD 已经丢失原字节，不能可靠恢复 |

## 相关上游 issue

截至 2026-11-29，以下问题均为 open：

| Issue | 状态 | 覆盖范围 |
| --- | --- | --- |
| [#54836](https://github.com/openai/codex/issues/54836) | open | Windows CP936 普通 pipe 输出被当作 UTF-8；PowerShell UTF-8 前缀不能完全解决 |
| [#63275](https://github.com/openai/codex/issues/63275) | open | 原始字节截断切断多字节 UTF-8，并触发整缓冲区 `chardetng` 误判 |
| [#64139](https://github.com/openai/codex/issues/64139) | open | Windows PowerShell 5.1 将非 ASCII 文本管道给原生程序时变成 `?` |
| [#23044](https://github.com/openai/codex/issues/23044) | open | PowerShell 5.1 在非英语区域按 ANSI 代码页读取 UTF-8 文件 |

历史背景：PR [#6182](https://github.com/openai/codex/pull/6182) 曾加入“智能编码检测”，但没有解决流式字节边界和截断后的整缓冲区误判；#63275 正是在当前实现上复现了新的边界问题。

## 建议的源码修复

### 第一阶段：消除传输边界损坏

为 stdout 和 stderr 分别建立有状态的增量解码器：

```text
raw bytes
  -> encoding detector/decoder state
  -> complete UTF-8 String chunks
  -> HeadTailBuffer / event stream / model
```

最低要求：

- 每个命令的每个输出流维护独立解码状态。
- 不完整的 UTF-8 尾字节保留到下一块，不得输出 `U+FFFD`。
- 事件层只能接收已经完成字符边界的文本块。
- stdout 和 stderr 不能共用隐含的编码状态。

### 第二阶段：增加 Windows 代码页回退

在 Windows 上，严格 UTF-8 失败后应优先使用明确的本地代码页：

- 简体中文环境使用 CP936/GBK。
- 可通过 `GetOEMCP()`、`GetACP()` 或控制台代码页取得候选编码。
- 对已知 Windows 代码页使用 `encoding_rs::GBK` 等确定性解码器。
- `chardetng` 只能作为最后回退，不能对已经因截断而不完整的缓冲区做全局猜测。

建议顺序：

1. 严格 UTF-8。
2. Windows 系统代码页。
3. 明确声明的进程编码。
4. 统计检测。
5. 有损 UTF-8，并且保留原始字节供恢复。

### 第三阶段：截断必须按字符处理

不能对未知编码的原始字节直接截成 head/tail。可选实现：

- 对小输出先完整解码，再按 Unicode 字符或 token 截断。
- 对大输出使用带状态的流式解码，分别维护解码后的 head 和 tail。
- 省略字节数按原始字节统计，但文本边界必须对齐完整字符。
- 不允许把 head 末尾半个字符和 omission marker 拼在一起。

### 第四阶段：保留原始输出

结构化通知和模型上下文可以使用解码后的字符串，但原始字节应当保留在服务端 transcript 或诊断字段中。这样即使显示层解码失败，也可以从原始字节重新生成，而不是永久传播 `U+FFFD`。

## 回归测试矩阵

至少覆盖以下组合：

| 维度 | 取值 |
| --- | --- |
| Windows | Windows 10 zh-CN、Windows 11 zh-CN |
| 代码页 | 936、65001 |
| Shell | pwsh 7、Windows PowerShell 5.1、CMD、Git Bash |
| 生产者 | PowerShell、CMD、原生 exe、Python、Git |
| 输出 | ASCII、中文、emoji、混合 stdout/stderr |
| 边界 | 7/8 KiB、1 MiB、截断前 1–4 字节 |
| 长度 | 短输出、超过 1 MiB、头尾都被截断 |

必须添加的测试：

1. `中` 的 3 个 UTF-8 字节分别跨两个读取块。
2. CP936 双字节汉字跨读取块。
3. 合法 UTF-8 缓冲区在字符中间截断。
4. 500 KiB stdout + 700 KiB stderr 聚合后被截断。
5. 超过 1 MiB 的重复中文输出经过 head/tail buffer。
6. PowerShell 5.1 将中文管道给 `git commit -F -`。
7. Python 默认 stdout 和显式 UTF-8 stdout。
8. 已出现的 `U+FFFD` 不作为后续编辑的输入。

验收标准：

- 输出中不得出现由传输边界制造的 `U+FFFD`。
- 截断后的文本必须是完整 Unicode 字符。
- CP936 中文不得被猜成 Windows-1251、IBM866、Windows-1252 或其他代码页。
- stdout/stderr 交错时不能互相污染解码状态。
- 长输出可以在有明确省略标记的情况下截断，但保留下来的文本必须正确。

## 二进制补丁评估

可以在二进制上做 hook，但不是首选方案：

- 当前 Windows 程序约 407 MB，Rust 优化构建中相关函数可能被内联。
- `from_utf8_lossy` 可能存在多个调用点和多个单态化版本，补一个点不能覆盖全链路。
- Rust 没有稳定 ABI，不能依赖符号布局。
- 每次升级都会覆盖补丁。
- 修改后的签名二进制可能被安全软件、更新器或完整性检查拒绝。
- 通过 Detours 拦截 `ReadFile` 会同时影响文件读取、管道和其他 I/O，风险远高于修复 Codex 自身输出层。

更合理的路线：

1. 基于开源源码建立补丁分支。
2. 先修复“流式解码 + Unicode 截断”，再补 Windows 代码页回退。
3. 在 Windows 10/11 zh-CN 上运行上述测试矩阵。
4. 生成可复现的本地构建。
5. 将最小修复提交为上游 PR。

## 当前建议

在修复合并前，不应再宣称通过某个 Windows 设置、PowerShell profile 或 hook 参数可以彻底根治。

短期内：

- 对必须精确传播的中文数据，避免依赖 shell stdout 作为唯一边界。
- 让程序把结构化结果直接写入显式 UTF-8 文件，再由读取端以 UTF-8 读取。
- 不把已含 `U+FFFD` 的文本写回源文件、自动化提示或长期记忆。

长期修复：

- 跟踪 #54836、#63275、#64139。
- 以源码补丁修复流式编码状态、代码页回退和截断边界。
- 为简体中文 Windows 建立 CI 回归测试。
