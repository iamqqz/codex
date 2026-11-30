<#
.SYNOPSIS
Migrates wkpc from the npm Codex install to the P15 standalone layout.

.DESCRIPTION
Installs the qqz 0.172.0 standalone release, verifies and repairs the known
CRLF SQLx checksums after backing up every database, creates the current and
visible-bin junctions, updates the user PATH, aligns the P15 runtime switches,
and removes the conflicting npm @openai/codex command only after the standalone
binary has been verified.

All Codex processes must be closed before the real deployment. -DryRun performs
read-only checks and prints the plan.
#>
[CmdletBinding()]
param(
    [string]$PackageZip = "E:\entrust\mypc\codex\stable-0.172.0-qqz\codex-qqz-stable-0.172.0-3d86e43b-imefix-20261130-full.zip",
    [string]$MigrationManifest = "E:\entrust\mypc\codex\codex-migrations-0.172.0.json",
    [string]$RepairScript = "E:\entrust\mypc\codex\repair-codex-migration-checksums.py",
    [string]$ValidatorScript = "E:\entrust\mypc\codex\validate-wkpc-codex-files.py",
    [string]$ReleaseName = "custom-stable-0.172.0-3d86e43b-20261130-imefix",
    [string]$Python = "python",
    [switch]$DryRun,
    [switch]$SkipConfigAlignment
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

    $actual = Get-Sha256 -Path $Path
    if ($actual -ne $Expected) {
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

function Get-CodexProcesses {
    return @(
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object {
                $_.ProcessName -in @("codex", "codex-exec-server", "codex-code-mode-host")
            }
    )
}

function Assert-CodexStopped {
    $running = @(Get-CodexProcesses)
    if ($running.Count -gt 0) {
        $details = ($running |
            ForEach-Object { "$($_.ProcessName)($($_.Id))" }) -join ", "
        throw "Codex is still running: $details. Close every Codex window on wkpc and rerun."
    }
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Text
    )

    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Set-Or-Insert-TomlString {
    param(
        [string]$Text,
        [string]$Key,
        [string]$Value
    )

    $escapedKey = [regex]::Escape($Key)
    $pattern = "(?m)^(\s*$escapedKey\s*=\s*)(?:`"[^`"\r\n]*`"|'[^'\r\n]*'|[^\r\n#]+)"
    if ([regex]::IsMatch($Text, $pattern)) {
        return [regex]::Replace(
            $Text,
            $pattern,
            ('${1}"' + $Value.Replace('$', '$$') + '"'),
            1
        )
    }

    $newline = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $section = [regex]::Match($Text, "(?m)^\[")
    $line = "$Key = `"$Value`"$newline"
    if ($section.Success) {
        return $Text.Insert($section.Index, $line)
    }
    if (-not $Text.EndsWith($newline)) {
        $Text += $newline
    }
    return $Text + $line
}

function Add-ForegroundWhitelistEntry {
    param(
        [string]$Text,
        [string[]]$Entries
    )

    $match = [regex]::Match(
        $Text,
        "(?m)^(?<prefix>\s*foreground_whitelist\s*=\s*\[)(?<items>[^\]]*)(?<suffix>\].*)$"
    )
    if (-not $match.Success) {
        throw "foreground_whitelist was not found in the faqiao config."
    }

    $values = @(
        [regex]::Matches($match.Groups["items"].Value, '"([^"]+)"') |
            ForEach-Object { $_.Groups[1].Value }
    )
    foreach ($entry in $Entries) {
        if ($values -notcontains $entry) {
            $values += $entry
        }
    }

    $rendered = ($values | ForEach-Object { '"' + $_ + '"' }) -join ", "
    return $Text.Remove($match.Index, $match.Length).Insert(
        $match.Index,
        $match.Groups["prefix"].Value + $rendered + $match.Groups["suffix"].Value
    )
}

function Ensure-Junction {
    param(
        [string]$LinkPath,
        [string]$TargetPath,
        [string]$BackupPath
    )

    if (Test-Path -LiteralPath $LinkPath) {
        $item = Get-Item -LiteralPath $LinkPath -Force
        if ($item.LinkType -ne "Junction") {
            throw "Refusing to replace non-junction path $LinkPath."
        }
        Rename-Item -LiteralPath $LinkPath -NewName (Split-Path -Leaf $BackupPath)
    }

    New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath | Out-Null
}

$codexHome = if ([string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
    Join-Path $env:USERPROFILE ".codex"
} else {
    $env:CODEX_HOME
}
$standalone = Join-Path $codexHome "packages\standalone"
$releases = Join-Path $standalone "releases"
$release = Join-Path $releases $ReleaseName
$current = Join-Path $standalone "current"
$visibleBin = Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin"
$configPath = Join-Path $codexHome "config.toml"
$profilePath = Join-Path $env:USERPROFILE "Documents\PowerShell\Microsoft.PowerShell_profile.ps1"
$faqiaoConfig = Join-Path $env:LOCALAPPDATA "nvim\ime_helper\config.toml"
$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$backupRoot = Join-Path $codexHome "backups\standalone-migration-$timestamp"

foreach ($required in @($PackageZip, $MigrationManifest, $RepairScript, $ValidatorScript, $configPath, $profilePath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "Required file not found: $required"
    }
}

Assert-Sha256 `
    -Path $PackageZip `
    -Expected "AD412FBC5ED5E45DF05141382CB5359E61DECBC695CA87AD408519AAC71386E6" `
    -Description "Package archive"
Assert-Sha256 `
    -Path $MigrationManifest `
    -Expected "D965B4CF5227D423754AF21DAECFEE128488128B596BA3DE1EAF456549DA7A67" `
    -Description "Migration manifest"
Assert-Sha256 `
    -Path $RepairScript `
    -Expected "7088E0090ECF4315FE837A43F8E7F3D6A93D340CDEF13D08752A489E6DAF9F3E" `
    -Description "Migration repair helper"
Assert-Sha256 `
    -Path $ValidatorScript `
    -Expected "06E013975D58D0C03319321BB3C9AF2E09D7FF543D58D40AB6757E1FC4E36CC8" `
    -Description "Config validation helper"

$running = @(Get-CodexProcesses)
if ($running.Count -gt 0) {
    Write-Warning "Codex is currently running: $((($running | ForEach-Object { $_.Id }) -join ', ')). A real deployment will require all Codex processes to be closed."
}

Write-Step "Checking SQLx migration compatibility"
$migrationCheckText = @(
    & $Python $RepairScript `
    --codex-home $codexHome `
    --manifest $MigrationManifest `
    --mode check 2>&1
) -join "`n"
Write-Output $migrationCheckText
if ($LASTEXITCODE -ne 0) {
    throw "Migration compatibility check failed. No deployment changes were made."
}
try {
    $migrationCheck = $migrationCheckText | ConvertFrom-Json
} catch {
    throw "Could not parse the migration compatibility result: $($_.Exception.Message)"
}
$needsMigrationRepair = [int]$migrationCheck.totalCrlf -gt 0

$npmCommand = Get-Command npm -ErrorAction SilentlyContinue
$npmCodex = $null
if ($npmCommand) {
    $npmCodex = & npm ls --global --depth=0 "@openai/codex" 2>&1
}

Write-Step "Planned release: $release"
Write-Step "Visible command: $visibleBin\codex.exe"
if ($npmCodex) {
    Write-Step "Legacy npm package will be removed: $($npmCodex -join ' ')"
}
if ($SkipConfigAlignment) {
    Write-Step "P15 config/profile/IME alignment: skipped"
} else {
    Write-Step "P15 config/profile/IME alignment: enabled"
}

if ($DryRun) {
    Write-Step "Dry run complete. No files were changed."
    return
}

Assert-CodexStopped
New-Item -ItemType Directory -Force -Path $backupRoot | Out-Null

foreach ($source in @($configPath, $profilePath, $faqiaoConfig)) {
    if (Test-Path -LiteralPath $source -PathType Leaf) {
        Copy-Item -LiteralPath $source -Destination (Join-Path $backupRoot (Split-Path -Leaf $source))
    }
}

$npmPrefix = if ($npmCommand) { (& npm prefix -g).Trim() } else { $null }
$legacyShimDir = Join-Path $backupRoot "legacy-npm-shims"
if ($npmPrefix) {
    New-Item -ItemType Directory -Force -Path $legacyShimDir | Out-Null
    foreach ($name in @("codex", "codex.cmd", "codex.ps1")) {
        $source = Join-Path $npmPrefix $name
        if (Test-Path -LiteralPath $source -PathType Leaf) {
            Copy-Item -LiteralPath $source -Destination (Join-Path $legacyShimDir $name)
        }
    }
}

$staging = Join-Path $releases ".staging-$ReleaseName-$PID"
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-standalone-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $releases, $staging, $tempRoot | Out-Null

try {
    Write-Step "Extracting standalone package"
    tar -xf $PackageZip -C $tempRoot
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to extract $PackageZip."
    }

    $stagedCodex = Join-Path $tempRoot "bin\codex.exe"
    $stagedExecServer = Join-Path $tempRoot "bin\codex-exec-server.exe"
    Assert-Sha256 `
        -Path $stagedCodex `
        -Expected "AA60CF90218C53570CFAE7FD7A3E392B6716F7F9A9D3D5594B0650A9FD3239A5" `
        -Description "codex.exe"
    Assert-Sha256 `
        -Path $stagedExecServer `
        -Expected "0689C68809A05C614F4BD7C59F489D58055FED60D51909D936A33CB5E1062BB5" `
        -Description "codex-exec-server.exe"
    Assert-Version -Executable $stagedCodex -ExpectedVersion "0.172.0"
    Assert-Version -Executable $stagedExecServer -ExpectedVersion "0.172.0"

    Copy-Item -Path (Join-Path $tempRoot "*") -Destination $staging -Recurse
    if (Test-Path -LiteralPath $release) {
        $installedCodex = Join-Path $release "bin\codex.exe"
        Assert-Sha256 `
            -Path $installedCodex `
            -Expected "AA60CF90218C53570CFAE7FD7A3E392B6716F7F9A9D3D5594B0650A9FD3239A5" `
            -Description "Existing release codex.exe"
        Remove-Item -LiteralPath $staging -Recurse -Force
    } else {
        Move-Item -LiteralPath $staging -Destination $release
    }
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $staging) {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($needsMigrationRepair) {
    Write-Step "Repairing SQLx migration checksums with database backups"
    $sqliteBackup = Join-Path $backupRoot "sqlite"
    & $Python $RepairScript `
        --codex-home $codexHome `
        --manifest $MigrationManifest `
        --mode apply `
        --backup-dir $sqliteBackup
    if ($LASTEXITCODE -ne 0) {
        throw "SQLx migration repair failed. Restore from $sqliteBackup before starting Codex."
    }
} else {
    Write-Step "SQLx checksums already compatible; skipping database rewrite and backup"
}

Write-Step "Creating current and visible-bin junctions"
$currentBackup = Join-Path $standalone "current.before-standalone-$timestamp"
Ensure-Junction -LinkPath $current -TargetPath $release -BackupPath $currentBackup

$visibleParent = Split-Path -Parent $visibleBin
New-Item -ItemType Directory -Force -Path $visibleParent | Out-Null
$visibleBackup = Join-Path $visibleParent "bin.before-standalone-$timestamp"
Ensure-Junction -LinkPath $visibleBin -TargetPath (Join-Path $current "bin") -BackupPath $visibleBackup

$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$pathEntries = @($userPath -split ";" | Where-Object { $_ -and $_ -ne $visibleBin })
$newUserPath = (@($visibleBin) + $pathEntries) -join ";"
[Environment]::SetEnvironmentVariable("Path", $newUserPath, "User")
$env:Path = "$visibleBin;$env:Path"

if (-not $SkipConfigAlignment) {
    Write-Step "Aligning P15 runtime settings"
    $configText = Get-Content -Raw -Encoding UTF8 -LiteralPath $configPath
    $configText = Set-Or-Insert-TomlString -Text $configText -Key "approval_policy" -Value "never"
    Write-Utf8NoBom -Path $configPath -Text $configText
    & $Python $ValidatorScript --kind codex --path $configPath
    if ($LASTEXITCODE -ne 0) {
        throw "Updated Codex config did not parse or approval_policy is not never."
    }

    [Environment]::SetEnvironmentVariable("CODEX_VIM_IME_SWITCH", "1", "User")
    $env:CODEX_VIM_IME_SWITCH = "1"

    $profileText = Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath
    if ($profileText -notmatch "CODEX_VIM_IME_SWITCH") {
        $anchor = 'if ($__interactiveTerminal) {'
        if (-not $profileText.Contains($anchor)) {
            throw "Could not find the interactive-terminal block in $profilePath."
        }
        $newline = if ($profileText.Contains("`r`n")) { "`r`n" } else { "`n" }
        $insertion = $anchor + $newline + "    `$env:CODEX_VIM_IME_SWITCH = '1'"
        $profileText = $profileText.Replace($anchor, $insertion)
        Write-Utf8NoBom -Path $profilePath -Text $profileText
    }

    if (Test-Path -LiteralPath $faqiaoConfig -PathType Leaf) {
        $faqiaoText = Get-Content -Raw -Encoding UTF8 -LiteralPath $faqiaoConfig
        $faqiaoText = Add-ForegroundWhitelistEntry `
            -Text $faqiaoText `
            -Entries @("openconsole.exe", "codex.exe")
        Write-Utf8NoBom -Path $faqiaoConfig -Text $faqiaoText
        & $Python $ValidatorScript --kind faqiao --path $faqiaoConfig
        if ($LASTEXITCODE -ne 0) {
            throw "Updated faqiao config did not parse or is missing the Codex whitelist entries."
        }
        Write-Step "faqiao whitelist updated; restart faqiao/terminal before testing IME switching"
    }
}

Write-Step "Verifying standalone executable"
& $visibleBin\codex.exe --version
if ($LASTEXITCODE -ne 0) {
    throw "Standalone codex.exe failed its version check."
}

if (-not $npmCodex) {
    Write-Step "No legacy npm @openai/codex installation found"
} else {
    Write-Step "Removing legacy npm @openai/codex"
    & npm uninstall --global "@openai/codex"
    if ($LASTEXITCODE -ne 0) {
        throw "npm uninstall failed. The standalone release remains installed, but the npm command may still take precedence."
    }
}

if ($npmPrefix) {
    foreach ($name in @("codex", "codex.cmd", "codex.ps1")) {
        $legacy = Join-Path $npmPrefix $name
        if (Test-Path -LiteralPath $legacy -PathType Leaf) {
            $destination = Join-Path $legacyShimDir $name
            if (-not (Test-Path -LiteralPath $destination)) {
                Move-Item -LiteralPath $legacy -Destination $destination
            } else {
                Remove-Item -LiteralPath $legacy -Force
            }
        }
    }
}

$resolved = @(Get-Command codex -All -ErrorAction Stop)
if ($resolved.Count -eq 0 -or $resolved[0].Source -ne (Join-Path $visibleBin "codex.exe")) {
    throw "codex still resolves to $($resolved[0].Source) instead of $visibleBin\codex.exe."
}
Assert-Version -Executable $resolved[0].Source -ExpectedVersion "0.172.0"

$deployment = [ordered]@{
    deployedAt = (Get-Date).ToString("o")
    previousMode = "npm"
    release = $release
    current = $current
    visibleBin = $visibleBin
    backupRoot = $backupRoot
    npmUninstalled = [bool]$npmCodex
    configAligned = -not [bool]$SkipConfigAlignment
    resolvedCodex = $resolved[0].Source
}
$deployment |
    ConvertTo-Json -Depth 5 |
    Set-Content -LiteralPath (Join-Path $backupRoot "deployment.json") -Encoding UTF8

Write-Step "Deployment complete"
Write-Step "codex -> $($resolved[0].Source)"
Write-Step "Backup: $backupRoot"
Write-Step "Open a new terminal before testing. Restart faqiao before testing P15 IME switching."
