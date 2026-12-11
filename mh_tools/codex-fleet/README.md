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

配置或重新核对四台启动器：

```powershell
pwsh -File mh_tools\codex-fleet\configure-app-server-default-directory.ps1 `
    -Targets All `
    -DefaultDirectory D:\cdxrmt
```

该脚本分别处理 NSSM 服务与计划任务。ct01、ct02 的
`run-app-server.ps1` 会被更新，并保留带时间戳的备份。配置通过
app-server 的 SYSTEM 执行上下文完成，随后由独立的一次性计划任务重启
对应运行器，最后等待 `/readyz` 返回 200。

## P15 旧入口

P15 原有 `codex-wkpc.ps1` 使用固定远端端口 `8765` 和
`CODEX_REMOTE_TOKEN`。旧文件已归档到：

```text
C:\Users\qiaozhu\.local\share\codex-remote\legacy\20261211-161654
```

活动 `codex-wkpc` 已改为统一包装器。
