<#
.SYNOPSIS
Creates a persistent global SSH key and helper for the wkpc second machine.

.DESCRIPTION
Run this script once from a normal qiaozhu PowerShell session on MYP15.
It creates the key under the global myp15 data root, grants the Codex sandbox
read access, authorizes the public key on wkpc, installs an automatic network
selection wrapper, adds convenient SSH aliases, and records the global entry
for future Codex sessions.

The wrapper prefers wkpc's current LAN address, then the older office LAN
address, and finally the EasyTier address.
#>
[CmdletBinding()]
param(
    [string]$GlobalRoot = "E:\config_and_data\myp15\ssh",
    [string]$KeyName = "wkpc_codex_ed25519"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message"
}

function Resolve-WkpcHost {
    $candidates = @(
        "192.168.47.104",
        "172.16.0.106",
        "10.126.126.2"
    )
    foreach ($candidate in $candidates) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $task = $client.ConnectAsync($candidate, 22)
            if ($task.Wait(1200) -and $client.Connected) {
                return $candidate
            }
        } catch {
        } finally {
            $client.Dispose()
        }
    }
    throw "wkpc is not reachable on port 22 at any known address."
}

function Test-CommandExit {
    param([string]$Action)
    if ($LASTEXITCODE -ne 0) {
        throw "$Action failed with exit code $LASTEXITCODE."
    }
}

$keyPath = Join-Path $GlobalRoot $KeyName
$publicKeyPath = "$keyPath.pub"
$knownHostsPath = Join-Path $GlobalRoot "known_hosts"
$wrapperPath = Join-Path $GlobalRoot "wkpc-ssh.ps1"
$readmePath = Join-Path $GlobalRoot "README.md"
$globalAgentsPath = Join-Path $env:USERPROFILE ".codex\AGENTS.md"
$userSshConfig = Join-Path $env:USERPROFILE ".ssh\config"
$remoteConnectionDoc = "E:\config_and_data\myp15\网络与连接\远程连接.md"

New-Item -ItemType Directory -Force -Path $GlobalRoot | Out-Null

if (-not (Test-Path -LiteralPath $keyPath -PathType Leaf)) {
    Write-Step "Generating persistent wkpc key"
    ssh-keygen -q -t ed25519 -N "" -C "codex-agent-wkpc-global" -f $keyPath
    Test-CommandExit "ssh-keygen"
} else {
    Write-Step "Reusing existing wkpc key: $keyPath"
}

if (-not (Test-Path -LiteralPath $publicKeyPath -PathType Leaf)) {
    throw "Public key missing for existing private key: $publicKeyPath"
}

Write-Step "Restricting key permissions and granting Codex sandbox read access"
& icacls $GlobalRoot /inheritance:r `
    /grant:r "qiaozhu:(OI)(CI)F" `
    "*S-1-5-18:(OI)(CI)F" `
    "BUILTIN\Administrators:(OI)(CI)F" `
    "$env:COMPUTERNAME\CodexSandboxUsers:(OI)(CI)RX" | Out-Null
Test-CommandExit "icacls"

$publicKey = (Get-Content -Raw -LiteralPath $publicKeyPath).Trim()
$restrictedPublicKey = (
    'from="192.168.47.0/16,172.16.0.0/24,10.126.126.0/24" ' + $publicKey
)
$encodedPublicKey = [Convert]::ToBase64String(
    [System.Text.Encoding]::UTF8.GetBytes($restrictedPublicKey)
)

$authorizedKeyInstaller = Join-Path $PSScriptRoot "install-wkpc-authorized-key.ps1"
if (-not (Test-Path -LiteralPath $authorizedKeyInstaller -PathType Leaf)) {
    throw "Authorized-key installer not found: $authorizedKeyInstaller"
}

$hostAddress = Resolve-WkpcHost
$sshOptions = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=5",
    "-o", "UserKnownHostsFile=$knownHostsPath",
    "-o", "StrictHostKeyChecking=accept-new"
)

Write-Step "Authorizing key on wkpc via $hostAddress"
$remoteInstallerPath = "E:/entrust/mypc/codex/install-wkpc-authorized-key.ps1"
& scp @sshOptions $authorizedKeyInstaller "qiaozhu@${hostAddress}:$remoteInstallerPath"
Test-CommandExit "scp"

$remoteCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File E:\entrust\mypc\codex\install-wkpc-authorized-key.ps1 -PublicKeyBase64 $encodedPublicKey"
& ssh @sshOptions -l qiaozhu $hostAddress $remoteCommand
Test-CommandExit "remote key authorization"

Write-Step "Testing the persistent key"
& ssh `
    -i $keyPath `
    -l qiaozhu `
    -o IdentitiesOnly=yes `
    -o BatchMode=yes `
    -o "UserKnownHostsFile=$knownHostsPath" `
    $hostAddress hostname
Test-CommandExit "persistent key test"

$wrapper = @'
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$RemoteCommand
)

$ErrorActionPreference = "Stop"
$keyPath = Join-Path $PSScriptRoot "wkpc_codex_ed25519"
$knownHostsPath = Join-Path $PSScriptRoot "known_hosts"
$candidates = @("192.168.47.104", "172.16.0.106", "10.126.126.2")
$hostAddress = $null

foreach ($candidate in $candidates) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($candidate, 22)
        if ($task.Wait(1000) -and $client.Connected) {
            $hostAddress = $candidate
            break
        }
    } catch {
    } finally {
        $client.Dispose()
    }
}

if (-not $hostAddress) {
    throw "wkpc is not reachable on port 22 at any known address."
}

Write-Host "wkpc via $hostAddress" -ForegroundColor DarkGray
& ssh `
    -i $keyPath `
    -l qiaozhu `
    -o IdentitiesOnly=yes `
    -o BatchMode=yes `
    -o ConnectTimeout=5 `
    -o "UserKnownHostsFile=$knownHostsPath" `
    $hostAddress $RemoteCommand
exit $LASTEXITCODE
'@
[System.IO.File]::WriteAllText(
    $wrapperPath,
    $wrapper,
    (New-Object System.Text.UTF8Encoding($false))
)

$sshConfigBlock = @"

# BEGIN CODEX-WKPC-GLOBAL
Host wkpc-global-lan
    HostName 192.168.47.104
    User qiaozhu
    IdentityFile $($keyPath.Replace('\', '/'))
    IdentitiesOnly yes
    UserKnownHostsFile $($knownHostsPath.Replace('\', '/'))
    ServerAliveInterval 15

Host wkpc-global-et
    HostName 10.126.126.2
    User qiaozhu
    IdentityFile $($keyPath.Replace('\', '/'))
    IdentitiesOnly yes
    UserKnownHostsFile $($knownHostsPath.Replace('\', '/'))
    ServerAliveInterval 15
# END CODEX-WKPC-GLOBAL
"@

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $userSshConfig) | Out-Null
$existingConfig = if (Test-Path -LiteralPath $userSshConfig) {
    Get-Content -Raw -LiteralPath $userSshConfig
} else {
    ""
}
if ($existingConfig -notmatch "BEGIN CODEX-WKPC-GLOBAL") {
    Copy-Item -LiteralPath $userSshConfig -Destination "$userSshConfig.bak-wkpc-global-$((Get-Date).ToString('yyyyMMdd-HHmmss'))" -ErrorAction SilentlyContinue
    [System.IO.File]::WriteAllText(
        $userSshConfig,
        $existingConfig.TrimEnd() + $sshConfigBlock,
        (New-Object System.Text.UTF8Encoding($false))
    )
}

$readme = @"
# wkpc global SSH access

- Private key: ``$keyPath``
- Public key: ``$publicKeyPath``
- Automatic wrapper: ``$wrapperPath``
- Preferred network: ``192.168.47.104``
- Previous office LAN: ``172.16.0.106``
- EasyTier fallback: ``10.126.126.2``

Usage:

```powershell
pwsh -NoProfile -File "$wrapperPath" "hostname"
```

The wrapper tests port 22 in the order above and always uses the dedicated key.
Never print or copy the private key into a project repository.
"@
[System.IO.File]::WriteAllText(
    $readmePath,
    $readme,
    (New-Object System.Text.UTF8Encoding($false))
)

$agentBlock = @"

## 全局第二机器 wkpc

涉及 wkpc 的远程检查或部署时，优先使用全局入口：

```powershell
pwsh -NoProfile -File "E:\config_and_data\myp15\ssh\wkpc-ssh.ps1" "hostname"
```

入口会自动探测 ``192.168.47.104``、``172.16.0.106``、``10.126.126.2``，并选择第一个可连通地址。凭据位于 ``E:\config_and_data\myp15\ssh\wkpc_codex_ed25519``，只用于 wkpc 远程管理；不得输出、复制或提交私钥。详细说明见同目录 ``README.md``。
"@

$agents = if (Test-Path -LiteralPath $globalAgentsPath) {
    Get-Content -Raw -LiteralPath $globalAgentsPath
} else {
    ""
}
if ($agents -notmatch "全局第二机器 wkpc") {
    Copy-Item -LiteralPath $globalAgentsPath -Destination "$globalAgentsPath.bak-wkpc-global-$((Get-Date).ToString('yyyyMMdd-HHmmss'))" -ErrorAction SilentlyContinue
    [System.IO.File]::WriteAllText(
        $globalAgentsPath,
        $agents.TrimEnd() + $agentBlock,
        (New-Object System.Text.UTF8Encoding($false))
    )
}

if (Test-Path -LiteralPath $remoteConnectionDoc -PathType Leaf) {
    $connectionDoc = Get-Content -Raw -Encoding UTF8 -LiteralPath $remoteConnectionDoc
    $marker = "<!-- CODEX-WKPC-GLOBAL -->"
    if ($connectionDoc -notmatch [regex]::Escape($marker)) {
        Copy-Item -LiteralPath $remoteConnectionDoc -Destination "$remoteConnectionDoc.bak-wkpc-global-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
        $docBlock = @"

$marker
## 2026-11-30：wkpc 全局 SSH 入口

- 当前办公内网：``192.168.47.104/16``，网关 ``192.168.47.1``。
- ``172.16.0.106`` 为旧办公网地址，当前不可达。
- EasyTier 备用地址：``10.126.126.2``。
- 专用全局 key：``E:\config_and_data\myp15\ssh\wkpc_codex_ed25519``。
- 自动选网入口：``E:\config_and_data\myp15\ssh\wkpc-ssh.ps1``。
"@
        [System.IO.File]::WriteAllText(
            $remoteConnectionDoc,
            $connectionDoc.TrimEnd() + $docBlock,
            (New-Object System.Text.UTF8Encoding($false))
        )
    }
}

Write-Step "Global wkpc access installed"
Write-Step "Wrapper: $wrapperPath"
Write-Step "SSH aliases: wkpc-global-lan, wkpc-global-et"
