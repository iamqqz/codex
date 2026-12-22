[CmdletBinding()]
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path,
    [string]$UpstreamVersion,
    [string]$ExpectedBranch,
    [string]$BaseTag,
    [string]$ForbiddenRef = "",
    [string]$FeatureName = "elevatedutf8-bashguard-vimime-imestatus",
    [int]$BuildNumber = 1,
    [string]$PackageVersion,
    [string]$CliPackageVersion,
    [string]$BasePackage,
    [string]$OutputPackage,
    [string]$CargoExe,
    [string]$RustcExe,
    [string]$CargoHome,
    [string]$TargetDir,
    [ValidateSet("release", "quick-release")]
    [string]$Profile = "release",
    [string]$ExpectedBaseHash,
    [switch]$Offline,
    [switch]$VerifyOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message"
}

function Invoke-Git {
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    $output = & git.exe -C $RepoRoot @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE."
    }
    if ($null -eq $output) {
        return
    }
    return @($output)
}

function Invoke-GitScalar {
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    $values = @(Invoke-Git -Arguments $Arguments)
    if ($values.Count -ne 1) {
        throw "git $($Arguments -join ' ') returned $($values.Count) lines, expected one."
    }
    return ([string]$values[0]).Trim()
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Remove-StaleReleaseTemp {
    param(
        [Parameter(Mandatory)]
        [string]$TempRoot,
        [TimeSpan]$MinimumAge = (New-TimeSpan -Hours 12)
    )

    if (-not (Test-Path -LiteralPath $TempRoot -PathType Container)) {
        return
    }
    $cutoff = [DateTime]::UtcNow - $MinimumAge
    Get-ChildItem -LiteralPath $TempRoot -Force | Where-Object {
        $_.Name -match '^(cargo-metadata|release-build)-' -and $_.LastWriteTimeUtc -lt $cutoff
    } | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Recurse -Force
    }
}

function Test-GitAncestor {
    param(
        [string]$Ancestor,
        [string]$Descendant
    )

    & git.exe -C $RepoRoot merge-base --is-ancestor $Ancestor $Descendant
    switch ($LASTEXITCODE) {
        0 { return $true }
        1 { return $false }
        default { throw "git merge-base failed with exit code $LASTEXITCODE." }
    }
}

if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
    throw "Repository root not found: $RepoRoot"
}

$cargoManifest = Join-Path $RepoRoot "codex-rs\Cargo.toml"
$workspaceVersion = [regex]::Match(
    (Get-Content -Raw -LiteralPath $cargoManifest),
    '(?m)^\[workspace\.package\]\s+version\s*=\s*"([^"]+)"'
).Groups[1].Value
if ([string]::IsNullOrWhiteSpace($workspaceVersion)) {
    throw "Could not read the workspace package version from $cargoManifest."
}
if ([string]::IsNullOrWhiteSpace($UpstreamVersion)) {
    $UpstreamVersion = $workspaceVersion
}
if ($workspaceVersion -ne $UpstreamVersion) {
    throw "Workspace version is '$workspaceVersion', expected upstream version '$UpstreamVersion'."
}
if ([string]::IsNullOrWhiteSpace($ExpectedBranch)) {
    $ExpectedBranch = "custom/main"
}
if ([string]::IsNullOrWhiteSpace($BaseTag)) {
    $BaseTag = "rust-v$UpstreamVersion"
}
if ([string]::IsNullOrWhiteSpace($FeatureName)) {
    throw "FeatureName is required."
}
if ($BuildNumber -lt 1) {
    throw "BuildNumber must be positive."
}
if ([string]::IsNullOrWhiteSpace($CargoExe)) {
    $CargoExe = Join-Path $RepoRoot "codex-rs\target\rust-toolchain\rustup\toolchains\1.99.1-x86_64-pc-windows-msvc\bin\cargo.exe"
}
if ([string]::IsNullOrWhiteSpace($RustcExe)) {
    $RustcExe = Join-Path (Split-Path -Parent $CargoExe) "rustc.exe"
}
if ([string]::IsNullOrWhiteSpace($CargoHome)) {
    $CargoHome = Join-Path $RepoRoot "codex-rs\target-cargo-home"
}

$baseCommitForName = Invoke-GitScalar -Arguments @("rev-parse", "--short=8", "$BaseTag^{}")
if ([string]::IsNullOrWhiteSpace($PackageVersion)) {
    $PackageVersion = "$UpstreamVersion-stable.$baseCommitForName.$FeatureName.qqz.$BuildNumber"
}
if ([string]::IsNullOrWhiteSpace($CliPackageVersion)) {
    $CliPackageVersion = "$UpstreamVersion-$FeatureName.qqz.$BuildNumber"
}
if ([string]::IsNullOrWhiteSpace($BasePackage)) {
    $BasePackage = Join-Path $RepoRoot "dist\codex-qqz-stable-$UpstreamVersion-$baseCommitForName-full.zip"
}
if ([string]::IsNullOrWhiteSpace($OutputPackage)) {
    $stamp = Get-Date -Format "yyyyMMdd"
    $OutputPackage = Join-Path $RepoRoot "dist\codex-qqz-$UpstreamVersion-qqz$BuildNumber-$stamp.zip"
}

$versionPattern = [regex]::Escape($UpstreamVersion)
if ($PackageVersion -notmatch "^$versionPattern-stable\.[0-9a-f]{8}\..+\.qqz\.\d+$") {
    throw "PackageVersion must identify the upstream baseline, feature, and qqz build number: $PackageVersion"
}
if ($CliPackageVersion -notmatch "^$versionPattern-[0-9A-Za-z.-]+\.qqz\.\d+$") {
    throw "CliPackageVersion must identify the feature and qqz build number: $CliPackageVersion"
}

$branch = Invoke-GitScalar -Arguments @("rev-parse", "--abbrev-ref", "HEAD")
if ($branch -ne $ExpectedBranch) {
    throw "Stable release build refused: branch is '$branch', expected '$ExpectedBranch'."
}

$workingTree = @(Invoke-Git -Arguments @("status", "--porcelain", "--untracked-files=all"))
if ($workingTree.Count -ne 0) {
    throw "Stable release build refused: worktree is not clean. Commit or stash all changes first."
}

$baseCommit = Invoke-GitScalar -Arguments @("rev-parse", "$BaseTag^{}")
$sourceCommit = Invoke-GitScalar -Arguments @("rev-parse", "HEAD")
$forbiddenCommit = $null
if (-not [string]::IsNullOrWhiteSpace($ForbiddenRef)) {
    $forbiddenCommit = Invoke-GitScalar -Arguments @("rev-parse", $ForbiddenRef)
}

if (-not (Test-GitAncestor -Ancestor $baseCommit -Descendant $sourceCommit)) {
    throw "Stable release build refused: source commit $sourceCommit does not descend from $BaseTag ($baseCommit)."
}
if (
    -not [string]::IsNullOrWhiteSpace($ForbiddenRef) -and
    (Test-GitAncestor -Ancestor $forbiddenCommit -Descendant $sourceCommit)
) {
    throw "Stable release build refused: $ForbiddenRef ($forbiddenCommit) is an ancestor of the source commit."
}

$cliManifest = Join-Path $RepoRoot "codex-rs\cli\Cargo.toml"
$declaredCliVersion = [regex]::Match(
    (Get-Content -Raw -LiteralPath $cliManifest),
    '(?m)^\[package\]\s+name\s*=\s*"codex-cli"\s+version\s*=\s*"([^"]+)"'
).Groups[1].Value
if ($declaredCliVersion -ne $CliPackageVersion) {
    throw "Stable release build refused: codex-cli version is '$declaredCliVersion', expected '$CliPackageVersion'."
}

$provenance = [ordered]@{
    schemaVersion = 1
    packageVersion = $PackageVersion
    cliPackageVersion = $CliPackageVersion
    featureName = $FeatureName
    sourceBranch = $branch
    sourceCommit = $sourceCommit
    baseTag = $BaseTag
    baseCommit = $baseCommit
    forbiddenRef = $ForbiddenRef
    forbiddenCommit = $forbiddenCommit
    cleanWorktree = $true
    buildProfile = $Profile
}

Write-Step "Source provenance"
$provenance | ConvertTo-Json -Depth 4

if ($VerifyOnly) {
    Write-Step "Stable source verification passed"
    return
}

foreach ($path in @($BasePackage, $CargoExe, $RustcExe)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required file not found: $path"
    }
}
if ([string]::IsNullOrWhiteSpace($ExpectedBaseHash)) {
    $ExpectedBaseHash = Get-Sha256 -Path $BasePackage
}
if (Test-Path -LiteralPath $OutputPackage) {
    throw "Output package already exists: $OutputPackage"
}
if ((Get-Sha256 -Path $BasePackage) -ne $ExpectedBaseHash) {
    throw "Base package hash mismatch."
}

$outputDirectory = Split-Path -Parent $OutputPackage
New-Item -ItemType Directory -Force -Path $outputDirectory | Out-Null
$finalProvenance = "$OutputPackage.provenance.json"
$tempRoot = Join-Path $RepoRoot "dist\ops\temp"
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
Remove-StaleReleaseTemp -TempRoot $tempRoot
$runRoot = Join-Path $tempRoot ("release-build-" + $PID + "-" + [guid]::NewGuid().ToString("N"))
$buildTemp = Join-Path $runRoot "tmp"
$workRoot = Join-Path $runRoot "package"
$stagedPackage = Join-Path $runRoot "package.zip"
$stagedProvenance = Join-Path $runRoot "package.zip.provenance.json"

$oldRustc = $env:RUSTC
$oldCargoHome = $env:CARGO_HOME
$oldTmp = $env:TMP
$oldTemp = $env:TEMP
$outputCreated = $false
try {
    New-Item -ItemType Directory -Force -Path $buildTemp, $workRoot | Out-Null
    if ([string]::IsNullOrWhiteSpace($TargetDir)) {
        $TargetDir = Join-Path $runRoot "target"
    }
    try {
        $env:RUSTC = $RustcExe
        $env:CARGO_HOME = $CargoHome
        $env:CARGO_NET_GIT_FETCH_WITH_CLI = "true"
        $env:TMP = $buildTemp
        $env:TEMP = $buildTemp
        $cargoArguments = @(
            "build",
            "--locked",
            "--profile", $Profile,
            "-p", "codex-cli",
            "-p", "codex-exec-server-cli",
            "--target-dir", $TargetDir
        )
        if ($Offline) {
            $cargoArguments = @("build", "--locked", "--offline", "--profile", $Profile, "-p", "codex-cli", "-p", "codex-exec-server-cli", "--target-dir", $TargetDir)
        }

        Write-Step "Building stable source with Cargo profile '$Profile'"
        Push-Location (Join-Path $RepoRoot "codex-rs")
        try {
            & $CargoExe @cargoArguments
            if ($LASTEXITCODE -ne 0) {
                throw "cargo build failed with exit code $LASTEXITCODE."
            }
        } finally {
            Pop-Location
        }
    } finally {
        $env:RUSTC = $oldRustc
        $env:CARGO_HOME = $oldCargoHome
        $env:TMP = $oldTmp
        $env:TEMP = $oldTemp
    }

    $builtCodex = Join-Path $TargetDir "$Profile\codex.exe"
    $builtExecServer = Join-Path $TargetDir "$Profile\codex-exec-server.exe"
    foreach ($path in @($builtCodex, $builtExecServer)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Cargo did not produce expected binary: $path"
        }
    }

    $postBuildCommit = Invoke-GitScalar -Arguments @("rev-parse", "HEAD")
    $postBuildWorkingTree = @(Invoke-Git -Arguments @("status", "--porcelain", "--untracked-files=all"))
    if ($postBuildCommit -ne $sourceCommit -or $postBuildWorkingTree.Count -ne 0) {
        throw "Stable release build refused: source changed while Cargo was running."
    }

    $codexHash = Get-Sha256 -Path $builtCodex
    $execServerHash = Get-Sha256 -Path $builtExecServer
    $builtAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

    Write-Step "Assembling package"
    tar.exe -xf $BasePackage -C $workRoot
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to extract base package."
    }

    Copy-Item -LiteralPath $builtCodex -Destination (Join-Path $workRoot "bin\codex.exe") -Force
    Copy-Item -LiteralPath $builtExecServer -Destination (Join-Path $workRoot "bin\codex-exec-server.exe") -Force
    if ((Get-Sha256 -Path (Join-Path $workRoot "bin\codex.exe")) -ne $codexHash) {
        throw "Staged codex.exe hash mismatch."
    }
    if ((Get-Sha256 -Path (Join-Path $workRoot "bin\codex-exec-server.exe")) -ne $execServerHash) {
        throw "Staged codex-exec-server.exe hash mismatch."
    }

    $packageJsonPath = Join-Path $workRoot "codex-package.json"
    $packageJson = Get-Content -Raw -LiteralPath $packageJsonPath | ConvertFrom-Json
    $packageJson.version = $PackageVersion
    $packageJson |
        ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $packageJsonPath -Encoding UTF8
    $stagedPackageVersion = (Get-Content -Raw -LiteralPath $packageJsonPath | ConvertFrom-Json).version
    if ($stagedPackageVersion -ne $PackageVersion) {
        throw "Staged package version mismatch: $stagedPackageVersion"
    }

    $provenance["builtAtUtc"] = $builtAt
    $provenance["codexSha256"] = $codexHash
    $provenance["execServerSha256"] = $execServerHash
    $provenance["packageSha256"] = $null
    $provenance |
        ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath (Join-Path $workRoot "BUILD_PROVENANCE.json") -Encoding UTF8

    $buildInfo = @"
Codex qqz stable release
========================

Package version: $PackageVersion
codex-cli version: $CliPackageVersion
Feature: $FeatureName
Source branch: $branch
Source commit: $sourceCommit
Base tag: $BaseTag
Base commit: $baseCommit
Forbidden ref: $ForbiddenRef
Forbidden commit: $forbiddenCommit
Worktree clean: true
Build profile: $Profile
Built at UTC: $builtAt

Binaries:
- codex.exe
  SHA-256 $codexHash
  version codex-cli $CliPackageVersion
- codex-exec-server.exe
  SHA-256 $execServerHash
  version codex-exec-server $UpstreamVersion

Local patches:
- Initialize elevated-sandbox PowerShell with `chcp.com 65001`.
- Decode Windows streamed output using the active Windows code page.
- Reject Windows-native executables/paths or PowerShell syntax when an explicit
  Bash request would otherwise be routed to WSL.
- Give external Windows console programs native input records during terminal
  handoff, preserving Backspace and Enter in Neovim.
- Synchronize the Windows input method editor with Vim Normal, Insert, and
  Replace modes while preserving selection-mode restoration.
- Show Vim Insert, Normal, Replace, and pending second-Esc state directly in
  the composer frame.
- Show a bracketed input-method state strip (language/Caps Lock, width,
  punctuation) on the composer's bottom border, starting near one-quarter
  width from the left, with fixed-width unknown placeholders and automatic
  disconnect reset.
- Show local conversation openers in the Agents overview and filter that
  overview to the current project or all projects.
- Preserve the existing stable $UpstreamVersion Vim/IME, UTF-16, and migration fixes.
- Keep update checks non-blocking by selecting `Skip` by default.
"@
    Set-Content -LiteralPath (Join-Path $workRoot "BUILD_INFO.txt") -Value $buildInfo -Encoding UTF8

    Write-Step "Creating release archive"
    Compress-Archive -Path (Join-Path $workRoot "*") -DestinationPath $stagedPackage -CompressionLevel Optimal

    $archiveEntries = @(tar.exe -tf $stagedPackage)
    foreach ($required in @(
        "bin/codex.exe",
        "bin/codex-exec-server.exe",
        "codex-resources/codex-command-runner.exe",
        "codex-package.json",
        "BUILD_INFO.txt",
        "BUILD_PROVENANCE.json"
    )) {
        if ($archiveEntries -notcontains $required) {
            throw "Release archive is missing $required."
        }
    }

    $codexVersion = (& (Join-Path $workRoot "bin\codex.exe") --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $codexVersion -ne "codex-cli $CliPackageVersion") {
        throw "codex.exe version check failed: expected 'codex-cli $CliPackageVersion', got '$codexVersion'."
    }
    & (Join-Path $workRoot "bin\codex-exec-server.exe") --version
    if ($LASTEXITCODE -ne 0) {
        throw "codex-exec-server.exe version check failed."
    }

    $packageHash = Get-Sha256 -Path $stagedPackage
    $provenance["packageSha256"] = $packageHash
    $provenance |
        ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath $stagedProvenance -Encoding UTF8

    Move-Item -LiteralPath $stagedPackage -Destination $OutputPackage
    $outputCreated = $true
    Move-Item -LiteralPath $stagedProvenance -Destination $finalProvenance

    Write-Step "Package: $OutputPackage"
    Write-Step "Size: $((Get-Item -LiteralPath $OutputPackage).Length)"
    Write-Step "SHA-256: $packageHash"
    Write-Step "Source commit: $sourceCommit"
} catch {
    if ($outputCreated) {
        if (Test-Path -LiteralPath $finalProvenance) {
            Remove-Item -LiteralPath $finalProvenance -Force
        }
        if (Test-Path -LiteralPath $OutputPackage) {
            Remove-Item -LiteralPath $OutputPackage -Force
        }
    }
    throw
} finally {
    if (Test-Path -LiteralPath $runRoot) {
        Remove-Item -LiteralPath $runRoot -Recurse -Force
    }
}
