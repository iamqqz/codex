[CmdletBinding()]
param(
    [string]$ManifestPath,
    [string]$PackageZip,
    [string]$ReleaseName,
    [string]$ExpectedPackageVersion,
    [string]$ExpectedCodexVersion,
    [string]$ExpectedExecServerVersion,
    [string]$ExpectedCodexHash,
    [string]$ExpectedExecServerHash,
    [string]$ExpectedPackageHash,
    [switch]$DryRun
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

function Assert-Sha256 {
    param(
        [string]$Path,
        [string]$Expected,
        [string]$Description
    )
    if ([string]::IsNullOrWhiteSpace($Expected)) {
        throw "$Description hash is required."
    }
    $actual = Get-Sha256 -Path $Path
    if ($actual -ne $Expected.ToUpperInvariant()) {
        throw "$Description SHA-256 mismatch. Expected $Expected, got $actual."
    }
}

function Assert-Version {
    param(
        [string]$Executable,
        [string]$ExpectedVersion
    )
    $output = @(& $Executable --version 2>&1)
    $exitCode = $LASTEXITCODE
    $text = $output -join "`n"
    if ($exitCode -ne 0 -or $text -notmatch [regex]::Escape($ExpectedVersion)) {
        throw "Unexpected version from ${Executable}:`n$text"
    }
}

if (-not [string]::IsNullOrWhiteSpace($ManifestPath)) {
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        throw "Deployment manifest not found: $ManifestPath"
    }
    $manifest = Get-Content -Raw -LiteralPath $ManifestPath | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace($PackageZip)) { $PackageZip = $manifest.packageZip }
    if ([string]::IsNullOrWhiteSpace($ReleaseName)) { $ReleaseName = $manifest.releaseName }
    if ([string]::IsNullOrWhiteSpace($ExpectedPackageVersion)) { $ExpectedPackageVersion = $manifest.packageVersion }
    if ([string]::IsNullOrWhiteSpace($ExpectedCodexVersion)) { $ExpectedCodexVersion = $manifest.codexVersion }
    if ([string]::IsNullOrWhiteSpace($ExpectedExecServerVersion)) { $ExpectedExecServerVersion = $manifest.execServerVersion }
    if ([string]::IsNullOrWhiteSpace($ExpectedCodexHash)) { $ExpectedCodexHash = $manifest.codexSha256 }
    if ([string]::IsNullOrWhiteSpace($ExpectedExecServerHash)) { $ExpectedExecServerHash = $manifest.execServerSha256 }
    if ([string]::IsNullOrWhiteSpace($ExpectedPackageHash)) { $ExpectedPackageHash = $manifest.packageSha256 }
}

foreach ($required in @(
    "PackageZip",
    "ReleaseName",
    "ExpectedPackageVersion",
    "ExpectedCodexVersion",
    "ExpectedExecServerVersion",
    "ExpectedCodexHash",
    "ExpectedExecServerHash",
    "ExpectedPackageHash"
)) {
    if ([string]::IsNullOrWhiteSpace((Get-Variable -Name $required -ValueOnly))) {
        throw "$required is required. Provide it directly or through ManifestPath."
    }
}

if (-not (Test-Path -LiteralPath $PackageZip -PathType Leaf)) {
    throw "Package not found: $PackageZip"
}

$codexHome = if ([string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
    Join-Path $env:USERPROFILE ".codex"
} else {
    $env:CODEX_HOME
}
$standalone = Join-Path $codexHome "packages\standalone"
$releases = Join-Path $standalone "releases"
$current = Join-Path $standalone "current"
$visibleBin = Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin"
$visibleExe = Join-Path $visibleBin "codex.exe"
$release = Join-Path $releases $ReleaseName
$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$backupRoot = Join-Path $codexHome "backups\deploy-$ReleaseName-$timestamp"
$backupCurrent = "$current.before-$ReleaseName-$timestamp"
$staging = Join-Path $releases ".staging-$ReleaseName-$PID"
$extractRoot = Join-Path $standalone ".extract-$ReleaseName-$PID"
$committedCurrent = $false

$currentItem = Get-Item -LiteralPath $current -Force
if ($currentItem.LinkType -ne "Junction") {
    throw "Refusing to replace non-junction current path: $current"
}
$visibleItem = Get-Item -LiteralPath $visibleBin -Force
if ($visibleItem.LinkType -ne "Junction") {
    throw "Refusing to operate with non-junction visible bin path: $visibleBin"
}

Write-Step "Verifying package"
Assert-Sha256 -Path $PackageZip -Expected $ExpectedPackageHash -Description "Package archive"

if (-not $DryRun) {
    New-Item -ItemType Directory -Force -Path $releases, $backupRoot | Out-Null
    New-Item -ItemType Directory -Path $extractRoot | Out-Null
}

try {
    if ($DryRun) {
        $inspectRoot = Join-Path $env:TEMP ("codex-deploy-inspect-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $inspectRoot | Out-Null
    } else {
        $inspectRoot = $extractRoot
    }

    tar.exe -xf $PackageZip -C $inspectRoot
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to extract package: $PackageZip"
    }

    $inspectCodex = Join-Path $inspectRoot "bin\codex.exe"
    $inspectExecServer = Join-Path $inspectRoot "bin\codex-exec-server.exe"
    $inspectPackageJson = Join-Path $inspectRoot "codex-package.json"
    $inspectProvenance = Join-Path $inspectRoot "BUILD_PROVENANCE.json"
    foreach ($path in @($inspectCodex, $inspectExecServer, $inspectPackageJson, $inspectProvenance)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Package is missing required file: $path"
        }
    }

    Assert-Sha256 -Path $inspectCodex -Expected $ExpectedCodexHash -Description "codex.exe"
    Assert-Sha256 -Path $inspectExecServer -Expected $ExpectedExecServerHash -Description "codex-exec-server.exe"
    Assert-Version -Executable $inspectCodex -ExpectedVersion $ExpectedCodexVersion
    Assert-Version -Executable $inspectExecServer -ExpectedVersion $ExpectedExecServerVersion

    $packageMetadata = Get-Content -Raw -LiteralPath $inspectPackageJson | ConvertFrom-Json
    if ($packageMetadata.version -ne $ExpectedPackageVersion) {
        throw "Package metadata version mismatch: $($packageMetadata.version)"
    }
    $provenance = Get-Content -Raw -LiteralPath $inspectProvenance | ConvertFrom-Json
    if ($provenance.packageVersion -ne $ExpectedPackageVersion) {
        throw "Provenance package version mismatch: $($provenance.packageVersion)"
    }
    if ($provenance.codexSha256 -ne $ExpectedCodexHash) {
        throw "Provenance codex hash mismatch: $($provenance.codexSha256)"
    }
    if ($provenance.execServerSha256 -ne $ExpectedExecServerHash) {
        throw "Provenance exec-server hash mismatch: $($provenance.execServerSha256)"
    }

    Write-Step "Release: $release"
    Write-Step "Package: $ExpectedPackageVersion"
    Write-Step "Codex: $ExpectedCodexVersion"
    if ($DryRun) {
        Write-Step "Dry run complete"
        return
    }

    if (Test-Path -LiteralPath $release) {
        Assert-Sha256 -Path (Join-Path $release "bin\codex.exe") -Expected $ExpectedCodexHash -Description "Existing release codex.exe"
        Assert-Sha256 -Path (Join-Path $release "bin\codex-exec-server.exe") -Expected $ExpectedExecServerHash -Description "Existing release codex-exec-server.exe"
        Remove-Item -LiteralPath $extractRoot -Recurse -Force
    } else {
        Move-Item -LiteralPath $extractRoot -Destination $staging
        Move-Item -LiteralPath $staging -Destination $release
    }

    if (Test-Path -LiteralPath $backupCurrent) {
        throw "Backup path already exists: $backupCurrent"
    }
    Rename-Item -LiteralPath $current -NewName (Split-Path -Leaf $backupCurrent)
    try {
        New-Item -ItemType Junction -Path $current -Target $release | Out-Null
        $committedCurrent = $true
    } catch {
        Rename-Item -LiteralPath $backupCurrent -NewName "current"
        throw
    }

    $resolvedCurrent = Get-Item -LiteralPath $current -Force
    if ($resolvedCurrent.LinkType -ne "Junction" -or
        @($resolvedCurrent.Target)[0] -ne $release) {
        throw "Current junction does not point to $release."
    }
    $resolvedVisible = Get-Item -LiteralPath $visibleBin -Force
    if ($resolvedVisible.LinkType -ne "Junction" -or
        @($resolvedVisible.Target)[0] -ne (Join-Path $current "bin")) {
        throw "Visible bin junction does not point to $current\bin."
    }

    Assert-Sha256 -Path $visibleExe -Expected $ExpectedCodexHash -Description "Visible codex.exe"
    Assert-Version -Executable $visibleExe -ExpectedVersion $ExpectedCodexVersion

    $deployment = [ordered]@{
        deployedAt = (Get-Date).ToString("o")
        release = $release
        current = $current
        visibleBin = $visibleBin
        packageZip = $PackageZip
        packageSha256 = $ExpectedPackageHash
        packageVersion = $ExpectedPackageVersion
        codexVersion = $ExpectedCodexVersion
        codexSha256 = $ExpectedCodexHash
        execServerSha256 = $ExpectedExecServerHash
        previousCurrent = $backupCurrent
        sourceCommit = $provenance.sourceCommit
        baseTag = $provenance.baseTag
    }
    $deployment |
        ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $backupRoot "deployment.json") -Encoding UTF8

    Write-Step "Deployment complete"
    Write-Step "codex -> $visibleExe"
    Write-Step "Rollback current: $backupCurrent"
} catch {
    if ($committedCurrent) {
        if (Test-Path -LiteralPath $current) {
            Remove-Item -LiteralPath $current -Force
        }
        if (Test-Path -LiteralPath $backupCurrent) {
            Rename-Item -LiteralPath $backupCurrent -NewName "current"
        }
    }
    throw
} finally {
    if (Test-Path -LiteralPath $extractRoot) {
        Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $staging) {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($DryRun -and (Test-Path -LiteralPath $inspectRoot)) {
        Remove-Item -LiteralPath $inspectRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
