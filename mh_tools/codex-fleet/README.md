# Codex Fleet

路由感知的 Codex app-server 客户端工具，面向 `wkpc`、`wkwj`、`ct01`、
`ct02` 四台 Windows 机器。

## 入口

- `codex-wkpc`
- `codex-wkwj`
- `codex-ct01`
- `codex-ct02`
- `codex-remote <target>`：底层和诊断入口
- `codex-fleet`：四机状态总览

日常调用：

```powershell
codex-ct01
codex-ct02 exec "检查当前机器状态"
```

诊断：

```powershell
codex-remote ct01 --doctor
codex-remote --list
codex-remote --help
```

## 选路

1. 读取本机 IPv4 地址和默认路由。
2. 同时读取 EasyTier `peer` 和 `route`。
3. 只有 `peer cost = p2p` 且 `route next_hop_ipv4 = DIRECT` 才认定为直达。
4. EasyTier 直达时保持 EasyTier。
5. EasyTier 中继或状态未知时，探测当前客户端可达的物理地址。
6. 物理地址必须通过 SSH、隧道和 app-server `/readyz` 校验。
7. 物理路径不可用时回退 EasyTier 中继。
8. wkpc、wkwj 优先使用各自 Caddy WSS；证书或健康检查失败时回退 SSH。

路由在 Codex 启动前确定，不在活动 WebSocket 会话中切换。详细依据见
`E:\config_and_data\xiechen_doc\01_工作环境\EasyTier网络连接情况.md`。

## 候选地址

| 目标 | EasyTier | `172` | 其他物理候选 |
|---|---|---|---|
| wkpc | `10.126.126.2` | `172.16.0.106` | 无 |
| wkwj | `10.126.126.3` | `172.16.0.125` | 无 |
| ct01 | `10.126.126.4` | `172.16.0.190` | `192.168.47.204` |
| ct02 | `10.126.126.5` | `172.16.0.154` | `192.168.10.225` |

不探测 PLC 地址。两台 CT 的 `192.168.250.11` 属于各自隔离网络。

## 部署

从 wkpc 的项目根目录执行：

```powershell
pwsh -File mh_tools\codex-fleet\install.ps1 -Targets All
```

安装内容：

- `%USERPROFILE%\.codex\tools\codex-remote.ps1`
- `%USERPROFILE%\.codex\tools\show-codex-fleet-status.ps1`
- `%USERPROFILE%\.local\bin\codex-remote.cmd`
- `%USERPROFILE%\.local\bin\codex-wkpc.cmd`
- `%USERPROFILE%\.local\bin\codex-wkwj.cmd`
- `%USERPROFILE%\.local\bin\codex-ct01.cmd`
- `%USERPROFILE%\.local\bin\codex-ct02.cmd`
- `%USERPROFILE%\.local\bin\codex-fleet.cmd`

安装器会将 `.local\bin` 放入用户 PATH，并校验三台客户端脚本哈希。

## app-server 默认目录

四台 app-server 的进程工作目录统一为 `D:\cdxrmt`。没有通过项目选择器
或包装器指定目录时，新任务使用该目录。

`wkpc`、`wkwj` 使用 NSSM（Non-Sucking Service Manager）服务作为主启动入口。
服务以各机器用户账户运行，启动类型为自动，位于 Windows 会话 0
（Session 0）；对应用户登录任务禁用，仅作故障回退。
服务密码由 Windows 服务管理器保存，不进入仓库或知识库。

在目标机器的管理员 PowerShell 中配置服务账户：

```powershell
pwsh -File mh_tools\codex-fleet\configure-codex-app-server-service-account.ps1 `
    -Machine Auto `
    -Port 18765
```

`LocalSystem` 账户运行在 Windows 会话 0 并不是天然故障：NSSM 安装会显式注入用户的
`CODEX_HOME`、`USERPROFILE`、`APPDATA` 和 `PATH`。但为了让 Git、脚本、
构建、MCP 和本地用户级能力使用正确身份，主服务应运行在用户账户下。
只有实际需要使用交互桌面时，才不能使用当前的无桌面服务模型。

仅在服务故障回退时注册或启用用户登录任务：

```powershell
pwsh -File mh_tools\codex-fleet\install-codex-app-server-user-task.ps1 `
    -Machine Auto `
    -WorkingDirectory D:\cdxrmt `
    -RestartNow
```

任务先运行准备脚本，停止同名旧服务并确认端口可用，然后由隐藏宿主程序
启动 `codex.exe app-server`。隐藏宿主使用无控制台窗口方式启动子进程，
并通过 Windows Job Object 把 app-server 生命周期绑定到计划任务；
停止任务时不会留下孤立进程。

用户登录任务使用交互、受限身份，普通任务无权停止仍在运行的同名服务。
该任务只应在旧服务已经停止或尚未安装时接管；由管理员用 `-RestartNow`
执行迁移时，安装进程可以停止旧服务，再由用户任务接管。

用户任务日志位于 `%LOCALAPPDATA%\CodexAppServer\logs`，包括准备脚本日志、
隐藏宿主输出、隐藏宿主错误流和隐藏宿主自身上下文错误日志。日志不写入仓库。

如果该机器已经明确改用用户登录任务作为主入口，并且用户任务为 `Running`
且 `/readyz` 返回 200，可在管理员 PowerShell 中删除旧服务注册：

```powershell
pwsh -File mh_tools\codex-fleet\remove-codex-app-server-legacy-service.ps1 `
    -Machine Auto
```

脚本会先验证用户任务正在运行、健康检查通过，并确认监听端口由该任务用户
名下、由任务隐藏宿主启动的 `codex.exe` 持有。确认无误后，脚本才把服务注册表项及 NSSM 参数备份到
`C:\ProgramData\CodexAppServer\install`，最后执行 `nssm remove`。删除只涉及
旧服务注册，不会删除 Codex 程序、令牌、日志或工作目录。当前 `wkpc`、
`wkwj` 都使用 NSSM 主服务，不应执行该删除脚本。

配置或重新核对四台启动器的工作目录：

```powershell
pwsh -File mh_tools\codex-fleet\configure-app-server-default-directory.ps1 `
    -Targets All `
    -DefaultDirectory D:\cdxrmt
```

该脚本分别处理用户登录任务、NSSM 兼容服务和带包装脚本的计划任务。
配置通过当前 app-server 的执行上下文完成，随后由同身份的一次性计划任务
重启对应运行器，最后等待 `/readyz` 返回 200。

## P15 旧入口

P15 原有 `codex-wkpc.ps1` 使用固定远端端口 `8765` 和
`CODEX_REMOTE_TOKEN`。旧文件已归档到：

```text
C:\Users\qiaozhu\.local\share\codex-remote\legacy\20261211-161654
```

活动 `codex-wkpc` 已改为统一包装器。
