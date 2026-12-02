[CmdletBinding()]
param(
    [string]$BasePackage = "E:\github\codex_qqz\dist\codex-qqz-stable-0.172.0-3d86e43b-full.zip",
    [string]$CodexExe = "E:\github\codex_qqz\codex-rs\target-cargo-home\build-target\quick-release\codex.exe",
    [string]$ExecServerExe = "E:\github\codex_qqz\codex-rs\target-cargo-home\build-target\quick-release\codex-exec-server.exe",
    [string]$OutputPackage = "E:\github\codex_qqz\dist\codex-qqz-stable-0.172.0-3d86e43b-elevatedutf8-bashguard-20261202-full.zip"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

throw @"
This unverified packager is disabled for stable releases.
Use scripts/build-codex-stable-release.ps1 from the custom/stable-0.172.0 worktree.
That script verifies the release tag ancestry, rejects origin/main and dirty sources,
and records the exact source commit in BUILD_PROVENANCE.json.
"@

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message"
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

$expectedBase = "99037E956C117E5A09E96995A8FAD8614E79BE9AD43887C595C71A248097F9C1"
$expectedCodex = "BFB043EBE230D6B1C306230D4EBCEAF714B920831E15C9164DCC84C97B06654F"
$expectedExecServer = "78DA24BE8E334E301ACDB402DEB19F21C570709AB6479D381D2975619686195A"

foreach ($path in @($BasePackage, $CodexExe, $ExecServerExe)) {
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
if ((Get-Sha256 -Path $ExecServerExe) -ne $expectedExecServer) {
    throw "New codex-exec-server.exe hash mismatch."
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
    Copy-Item -LiteralPath $ExecServerExe -Destination (Join-Path $workRoot "bin\codex-exec-server.exe") -Force
    $installedExecServer = Join-Path $workRoot "bin\codex-exec-server.exe"
    if ((Get-Sha256 -Path $installedExecServer) -ne $expectedExecServer) {
        throw "Staged exec-server hash mismatch."
    }

    $packageJsonPath = Join-Path $workRoot "codex-package.json"
    $packageJson = Get-Content -Raw -LiteralPath $packageJsonPath | ConvertFrom-Json
    $packageJson.version = "0.172.0-stable.3d86e43b.elevatedutf8-bashguard.qqz.2"
    $packageJson |
        ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $packageJsonPath -Encoding UTF8

    $buildInfo = @"
Codex qqz stable build - Elevated sandbox UTF-8 fix
==================================================

Upstream tag: rust-v0.172.0
Upstream annotated tag: fc3036dba44468096953f0e832f3fecd3adc0228
Upstream commit: 3d86e43b075adeba2193ec5c22ac92f55afd82e6
Local stable commit: 2e2f06e5a738a762033af7f66ac63365bc369024
Build date: 2026-12-02
Build profile: quick-release

Local patches:
- Initialize elevated-sandbox PowerShell with `chcp.com 65001` before
  starting the PowerShell host.
- Windows streamed output decoding using the active Windows code page.
- UTF-8-safe head/tail truncation.
- Vim Normal/Insert/Replace prompt and cursor styling.
- Optional faqiao IME synchronization via CODEX_VIM_IME_SWITCH=1.
- Harden Vim IME handshake, command acknowledgement, duplicate transition
  suppression, and diagnostic logging.
- Recognize BOM and BOM-less UTF-16LE/BE process output, including WSL launcher
  diagnostics, without misclassifying it as a legacy single-byte code page.
- Reject obvious Windows-native executables/paths or PowerShell syntax when a
  Windows command explicitly requests Bash while the default shell is PowerShell.
- Migration SQL LF rules for stable SQLx checksums.

Binaries:
- codex.exe
  SHA-256 BFB043EBE230D6B1C306230D4EBCEAF714B920831E15C9164DCC84C97B06654F
  version codex-cli 0.172.0
- codex-exec-server.exe
  SHA-256 78DA24BE8E334E301ACDB402DEB19F21C570709AB6479D381D2975619686195A
  version codex-exec-server 0.172.0
- codex-code-mode-host.exe and bundled resources come from the official
  @openai/codex 0.172.0 win32-x64 package.
"@
    Set-Content -LiteralPath (Join-Path $workRoot "BUILD_INFO.txt") -Value $buildInfo -Encoding UTF8

    $createdBinary = Join-Path $workRoot "bin\codex.exe"
    if ((Get-Sha256 -Path $createdBinary) -ne $expectedCodex) {
        throw "Staged codex.exe hash mismatch."
    }
    $createdExecServer = Join-Path $workRoot "bin\codex-exec-server.exe"
    if ((Get-Sha256 -Path $createdExecServer) -ne $expectedExecServer) {
        throw "Staged codex-exec-server.exe hash mismatch."
    }
    & $CodexExe --version
    if ($LASTEXITCODE -ne 0) {
        throw "codex.exe version check failed."
    }
    & $ExecServerExe --version
    if ($LASTEXITCODE -ne 0) {
        throw "codex-exec-server.exe version check failed."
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
