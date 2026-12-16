# Codex app-server 用户账户服务启动（wkwj）

日期：2026-12-14

## 目标

让 `wkwj` 的 Codex app-server 与 `wkpc` 使用相同的运行模型：

- NSSM（Non-Sucking Service Manager）管理 Windows 服务；
- 服务自动启动；
- 服务运行账户为目标用户，而不是 `LocalSystem`；
- 无图形桌面，位于 Windows 会话 0（Session 0）；
- 不需要用户先登录；
- 保留用户登录任务为故障回退。

## 当前配置

| 项目 | 值 |
|---|---|
| 服务名 | `CodexAppServer-wkwj` |
| 管理方式 | NSSM |
| 启动类型 | 自动 |
| 服务账户 | `WKWJ\wj` |
| 运行会话 | Windows 会话 0（Session 0） |
| 后端监听 | `ws://127.0.0.1:18765` |
| 工作目录 | `D:\cdxrmt` |
| 权限模式 | `danger-full-access`，审批策略 `never` |
| 用户任务 | `CodexAppServer-wkwj-user`，Disabled |

服务密码由 Windows 服务管理器保存，没有写入仓库、日志或知识库。

## 配置入口

在管理员 PowerShell 中执行：

```powershell
pwsh -File mh_tools\codex-fleet\configure-codex-app-server-service-account.ps1 `
    -Machine wkwj `
    -Port 18765
```

脚本执行以下操作：

1. 校验目标账户的安全标识符（SID）；
2. 通过安全交互获取目标账户密码；
3. 将密码仅提交给 Windows 服务管理器；
4. 将 NSSM 服务账户改为 `WKWJ\wj`；
5. 授予 `SeServiceLogonRight`；
6. 禁用并停止用户登录任务；
7. 重启服务并等待 `/readyz` 返回 200；
8. 验证 app-server 进程所有者与目标账户一致；
9. 失败时恢复并启动用户登录任务作为回退。

## 验证结果

2026-12-14 实测：

- 服务状态 `Running`；
- 服务启动类型 `Automatic`；
- 服务账户 `.\wj`；
- 本机 `/readyz` 返回 200；
- Caddy 远程健康入口返回 200；
- 远程 `whoami` 返回 `wkwj\wj`；
- 远程目录为 `D:\cdxrmt`；
- 进程位于 Windows 会话 0（Session 0）；
- 服务重启后远程身份仍为 `wkwj\wj`；
- 用户任务保持 Disabled。

## 回退

主服务无法启动或账户配置失效时：

```powershell
Stop-Service -Name CodexAppServer-wkwj -ErrorAction SilentlyContinue
Enable-ScheduledTask -TaskName CodexAppServer-wkwj-user
Start-ScheduledTask -TaskName CodexAppServer-wkwj-user
```

回退需要 `wj` 已登录，因为用户任务使用 Interactive、Limited 身份。

## 安全边界

当前 app-server 默认使用 `danger-full-access` 和 `never` 审批，远程能力令牌
具有较高权限。必须限制能力令牌、Caddy 入口和 SSH（安全外壳协议）访问的传播范围，不在
命令行、日志或文档中记录令牌值。
