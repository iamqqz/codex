[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$codexHome = if ([string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
    Join-Path $env:USERPROFILE ".codex"
} else {
    $env:CODEX_HOME
}
$standalone = Join-Path $codexHome "packages\standalone"
$current = Join-Path $standalone "current"
$visibleBin = Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin"
$visibleExe = Join-Path $visibleBin "codex.exe"
$profilePath = Join-Path $env:USERPROFILE "Documents\PowerShell\Microsoft.PowerShell_profile.ps1"
$faqiaoConfig = Join-Path $env:LOCALAPPDATA "nvim\ime_helper\config.toml"

$currentItem = Get-Item -LiteralPath $current -Force
$commands = @(
    Get-Command codex -All -ErrorAction SilentlyContinue |
        ForEach-Object {
            [ordered]@{
                commandType = [string]$_.CommandType
                source = $_.Source
            }
        }
)

$versionOutput = @(& $visibleExe --version 2>&1)
$versionExitCode = $LASTEXITCODE

$config = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $codexHome "config.toml")
$approvalMatch = [regex]::Match($config, '(?m)^\s*approval_policy\s*=\s*"([^"]+)"')

$whitelist = @()
if (Test-Path -LiteralPath $faqiaoConfig -PathType Leaf) {
    $faqiao = Get-Content -Raw -Encoding UTF8 -LiteralPath $faqiaoConfig
    $match = [regex]::Match($faqiao, "(?m)^\s*foreground_whitelist\s*=\s*\[([^\]]*)\]")
    if ($match.Success) {
        $whitelist = @(
            [regex]::Matches($match.Groups[1].Value, '"([^"]+)"') |
                ForEach-Object { $_.Groups[1].Value }
        )
    }
}

$result = [ordered]@{
    collectedAt = (Get-Date).ToString("o")
    hostname = [System.Net.Dns]::GetHostName()
    user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    ipv4 = @(
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike "127.*" } |
            Select-Object -ExpandProperty IPAddress
    )
    codexCommands = $commands
    versionOutput = $versionOutput
    versionExitCode = $versionExitCode
    currentTarget = @($currentItem.Target)
    visibleExists = Test-Path -LiteralPath $visibleExe -PathType Leaf
    visibleSha256 = if (Test-Path -LiteralPath $visibleExe -PathType Leaf) {
        (Get-FileHash -LiteralPath $visibleExe -Algorithm SHA256).Hash
    } else {
        $null
    }
    packageMetadata = Get-Content -Raw -LiteralPath (Join-Path $current "codex-package.json") |
        ConvertFrom-Json
    npmShims = @(
        foreach ($path in @(
            "C:\nvm4w\nodejs\codex",
            "C:\nvm4w\nodejs\codex.cmd",
            "C:\nvm4w\nodejs\codex.ps1"
        )) {
            [ordered]@{
                path = $path
                exists = Test-Path -LiteralPath $path
            }
        }
    )
    userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    approvalPolicy = if ($approvalMatch.Success) { $approvalMatch.Groups[1].Value } else { $null }
    vimImeEnvironment = [Environment]::GetEnvironmentVariable("CODEX_VIM_IME_SWITCH", "User")
    profileHasVimImeSetting = if (Test-Path -LiteralPath $profilePath) {
        (Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath).Contains("CODEX_VIM_IME_SWITCH")
    } else {
        $false
    }
    faqiaoWhitelist = $whitelist
    runningCodex = @(
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -in @("codex", "codex-exec-server", "codex-code-mode-host") } |
            Select-Object ProcessName, Id
    )
}

$result | ConvertTo-Json -Depth 8
