[CmdletBinding()]
param(
    [string]$BasePackage = "E:\github\codex_qqz\dist\codex-qqz-stable-0.172.0-3d86e43b-full.zip",
    [string]$CodexExe = "E:\github\codex_qqz\codex-rs\target-cargo-home\build-target\quick-release\codex.exe",
    [string]$OutputPackage = "E:\github\codex_qqz\dist\codex-qqz-stable-0.172.0-3d86e43b-imefix-20261130-full.zip"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message"
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

$expectedBase = "99037E956C117E5A09E96995A8FAD8614E79BE9AD43887C595C71A248097F9C1"
$expectedCodex = "AA60CF90218C53570CFAE7FD7A3E392B6716F7F9A9D3D5594B0650A9FD3239A5"
$expectedExecServer = "0689C68809A05C614F4BD7C59F489D58055FED60D51909D936A33CB5E1062BB5"

foreach ($path in @($BasePackage, $CodexExe)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required file not found: $path"
    }
}
if (Test-Path -LiteralPath $OutputPackage) {
    throw "Output package already exists: $OutputPackage"
}
if ((Get-Sha256 -Path $BasePackage) -ne $expectedBase) {
    throw "Base package hash mismatch."
}
if ((Get-Sha256 -Path $CodexExe) -ne $expectedCodex) {
    throw "New codex.exe hash mismatch."
}

$workRoot = Join-Path (Split-Path -Parent $OutputPackage) (".imefix-package-" + $PID + "-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
New-Item -ItemType Directory -Force -Path $workRoot | Out-Null

try {
    Write-Step "Extracting base package"
    tar -xf $BasePackage -C $workRoot
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to extract $BasePackage."
    }

    Copy-Item -LiteralPath $CodexExe -Destination (Join-Path $workRoot "bin\codex.exe") -Force
    $installedExecServer = Join-Path $workRoot "bin\codex-exec-server.exe"
    if ((Get-Sha256 -Path $installedExecServer) -ne $expectedExecServer) {
        throw "Base package exec-server hash mismatch."
    }

    $packageJsonPath = Join-Path $workRoot "codex-package.json"
    $packageJson = Get-Content -Raw -LiteralPath $packageJsonPath | ConvertFrom-Json
    $packageJson.version = "0.172.0-stable.3d86e43b.imefix.qqz.2"
    $packageJson |
        ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $packageJsonPath -Encoding UTF8

    $buildInfo = @"
Codex qqz stable build - IME handshake fix
===========================================

Upstream tag: rust-v0.172.0
Upstream annotated tag: fc3036dba44468096953f0e832f3fecd3adc0228
Upstream commit: 3d86e43b075adeba2193ec5c22ac92f55afd82e6
Local stable commit: 7855284b6dd7915df4ffe0293e77564cb84756d9
Build date: 2026-11-30
Build profile: quick-release

Local patches:
- Windows streamed output decoding using the active Windows code page.
- UTF-8-safe head/tail truncation.
- Vim Normal/Insert/Replace prompt and cursor styling.
- Optional faqiao IME synchronization via CODEX_VIM_IME_SWITCH=1.
- Harden Vim IME handshake, command acknowledgement, duplicate transition
  suppression, and diagnostic logging.
- Migration SQL LF rules for stable SQLx checksums.

Binaries:
- codex.exe
  SHA-256 AA60CF90218C53570CFAE7FD7A3E392B6716F7F9A9D3D5594B0650A9FD3239A5
  version codex-cli 0.172.0
- codex-exec-server.exe
  SHA-256 0689C68809A05C614F4BD7C59F489D58055FED60D51909D936A33CB5E1062BB5
  version codex-exec-server 0.172.0
- codex-code-mode-host.exe and bundled resources come from the official
  @openai/codex 0.172.0 win32-x64 package.
"@
    Set-Content -LiteralPath (Join-Path $workRoot "BUILD_INFO.txt") -Value $buildInfo -Encoding UTF8

    $createdBinary = Join-Path $workRoot "bin\codex.exe"
    if ((Get-Sha256 -Path $createdBinary) -ne $expectedCodex) {
        throw "Staged codex.exe hash mismatch."
    }
    & $createdBinary --version
    if ($LASTEXITCODE -ne 0) {
        throw "Staged codex.exe version check failed."
    }

    Write-Step "Creating release archive"
    Compress-Archive -Path (Join-Path $workRoot "*") -DestinationPath $OutputPackage -CompressionLevel Optimal

    $archiveEntries = @(tar -tf $OutputPackage)
    foreach ($required in @(
        "bin/codex.exe",
        "bin/codex-exec-server.exe",
        "codex-resources/codex-command-runner.exe",
        "codex-package.json",
        "BUILD_INFO.txt"
    )) {
        if ($archiveEntries -notcontains $required) {
            throw "Release archive is missing $required."
        }
    }

    Write-Step "Package: $OutputPackage"
    Write-Step "Size: $((Get-Item -LiteralPath $OutputPackage).Length)"
    Write-Step "SHA-256: $(Get-Sha256 -Path $OutputPackage)"
} catch {
    if (Test-Path -LiteralPath $OutputPackage) {
        Remove-Item -LiteralPath $OutputPackage -Force
    }
    throw
} finally {
    if (Test-Path -LiteralPath $workRoot) {
        Remove-Item -LiteralPath $workRoot -Recurse -Force
    }
}
