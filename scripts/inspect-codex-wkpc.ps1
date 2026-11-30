[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

function Get-PathSnapshot {
    param([string]$Path)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) {
        return [ordered]@{
            path = $Path
            exists = $false
        }
    }

    return [ordered]@{
        path = $item.FullName
        exists = $true
        mode = if ($item.PSIsContainer) { "directory" } else { "file" }
        linkType = $item.LinkType
        target = if ($item.Target) { @($item.Target) } else { @() }
        length = if ($item.PSIsContainer) { $null } else { $item.Length }
        lastWriteTime = $item.LastWriteTime.ToString("o")
    }
}

$codexHome = if ([string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
    Join-Path $env:USERPROFILE ".codex"
} else {
    $env:CODEX_HOME
}
$standalone = Join-Path $codexHome "packages\standalone"
$releases = Join-Path $standalone "releases"
$visibleBin = Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin"

$codexCommands = @(
    Get-Command codex -All -ErrorAction SilentlyContinue |
        ForEach-Object {
            [ordered]@{
                commandType = [string]$_.CommandType
                name = $_.Name
                source = $_.Source
                version = if ($_.Version) { $_.Version.ToString() } else { $null }
            }
        }
)

$npmPrefix = $null
$npmRoot = $null
$npmVersion = $null
$nodeVersion = $null
try { $npmPrefix = (& npm prefix -g 2>&1 | Out-String).Trim() } catch {}
try { $npmRoot = (& npm root -g 2>&1 | Out-String).Trim() } catch {}
try { $npmVersion = (& npm --version 2>&1 | Out-String).Trim() } catch {}
try { $nodeVersion = (& node --version 2>&1 | Out-String).Trim() } catch {}

$npmPackagePaths = @(
    "C:\nvm4w\nodejs\node_modules\@openai\codex",
    "C:\nvm4w\nodejs\node_modules\@openai\codex-win32-x64",
    "C:\nvm4w\nodejs\node_modules\@openai\codex\bin\codex.js",
    "C:\nvm4w\nodejs\node_modules\@openai\codex-win32-x64\vendor\x86_64-pc-windows-msvc\bin\codex.exe",
    "C:\nvm4w\nodejs\codex.cmd",
    "C:\nvm4w\nodejs\codex.ps1",
    "C:\nvm4w\nodejs\codex"
)

$npmPackageSnapshots = @(
    $npmPackagePaths |
        ForEach-Object {
            $snapshot = Get-PathSnapshot -Path $_
            if ($snapshot.exists -and $snapshot.mode -eq "file") {
                $snapshot["sha256"] = Get-FileHash -LiteralPath $_ -Algorithm SHA256 -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty Hash
            }
            $snapshot
        }
)

$npmNativeExe = Get-ChildItem -LiteralPath "C:\nvm4w\nodejs\node_modules\@openai\codex" -Recurse -Filter "codex.exe" -File -ErrorAction SilentlyContinue |
    Select-Object -First 1
$npmNativeSnapshot = $null
if ($npmNativeExe) {
    $npmNativeSnapshot = Get-PathSnapshot -Path $npmNativeExe.FullName
    $npmNativeSnapshot["sha256"] = Get-FileHash -LiteralPath $npmNativeExe.FullName -Algorithm SHA256 |
        Select-Object -ExpandProperty Hash
    $npmNativeVersion = @(& $npmNativeExe.FullName --version 2>&1)
    $npmNativeSnapshot["versionOutput"] = $npmNativeVersion
    $npmNativeSnapshot["versionExitCode"] = $LASTEXITCODE
}

$npmPackageJson = $null
$npmPackageJsonPath = "C:\nvm4w\nodejs\node_modules\@openai\codex\package.json"
if (Test-Path -LiteralPath $npmPackageJsonPath) {
    try {
        $package = Get-Content -Raw -LiteralPath $npmPackageJsonPath | ConvertFrom-Json
        $npmPackageJson = [ordered]@{
            name = $package.name
            version = $package.version
            bin = $package.bin
            optionalDependencies = $package.optionalDependencies
        }
    } catch {
        $npmPackageJson = [ordered]@{ error = $_.Exception.Message }
    }
}

$configPath = Join-Path $codexHome "config.toml"
$configSnapshot = $null
if (Test-Path -LiteralPath $configPath) {
    $section = "<root>"
    $sections = [ordered]@{}
    foreach ($line in Get-Content -LiteralPath $configPath) {
        if ($line -match '^\s*\[([^\]]+)\]\s*(?:#.*)?$') {
            $section = $Matches[1]
            if (-not $sections.Contains($section)) {
                $sections[$section] = @()
            }
        } elseif ($line -match '^\s*([A-Za-z0-9_.-]+)\s*=') {
            if (-not $sections.Contains($section)) {
                $sections[$section] = @()
            }
            $sections[$section] += $Matches[1]
        }
    }
    $configSnapshot = [ordered]@{
        exists = $true
        length = (Get-Item -LiteralPath $configPath).Length
        sha256 = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash
        sections = $sections
    }
} else {
    $configSnapshot = [ordered]@{ exists = $false }
}

$codexHomeEntries = @(
    if (Test-Path -LiteralPath $codexHome) {
        Get-ChildItem -LiteralPath $codexHome -Force -ErrorAction SilentlyContinue |
            Select-Object -First 100 |
            ForEach-Object {
                [ordered]@{
                    name = $_.Name
                    mode = if ($_.PSIsContainer) { "directory" } else { "file" }
                    length = if ($_.PSIsContainer) { $null } else { $_.Length }
                    linkType = $_.LinkType
                    target = if ($_.Target) { @($_.Target) } else { @() }
                }
            }
    }
)

$selectedCodexHomeEntries = @(
    foreach ($name in @(
        "AGENTS.md",
        "config.toml",
        "models.json",
        "auth.json",
        "version.json",
        "state_5.sqlite",
        "thread_history_1.sqlite",
        "logs_2.sqlite"
    )) {
        Get-PathSnapshot -Path (Join-Path $codexHome $name)
    }
)

$configValues = [ordered]@{}
if (Test-Path -LiteralPath $configPath) {
    foreach ($line in Get-Content -LiteralPath $configPath) {
        if ($line -match '^\s*(model|model_provider|model_catalog_json|forced_login_method|model_reasoning_effort|approval_policy|sandbox_mode|web_search|default_permissions)\s*=\s*(.*?)\s*(?:#.*)?$') {
            $configValues[$Matches[1]] = $Matches[2]
        }
    }
}

$stagedCodexRoot = "E:\entrust\mypc\codex\stable-0.172.0-qqz"
$stagedPackageZip = Join-Path $stagedCodexRoot "codex-qqz-stable-0.172.0-3d86e43b-full.zip"
$stagedPackageSnapshot = Get-PathSnapshot -Path $stagedPackageZip
if ($stagedPackageSnapshot.exists) {
    $stagedPackageSnapshot["sha256"] = Get-FileHash -LiteralPath $stagedPackageZip -Algorithm SHA256 |
        Select-Object -ExpandProperty Hash
}

$disk = Get-PSDrive -Name C -ErrorAction SilentlyContinue

$releaseEntries = @(
    if (Test-Path -LiteralPath $releases) {
        Get-ChildItem -LiteralPath $releases -Force -ErrorAction SilentlyContinue |
            ForEach-Object {
                [ordered]@{
                    name = $_.Name
                    mode = if ($_.PSIsContainer) { "directory" } else { "file" }
                    linkType = $_.LinkType
                    target = if ($_.Target) { @($_.Target) } else { @() }
                    lastWriteTime = $_.LastWriteTime.ToString("o")
                }
            }
    }
)

$standaloneEntries = @(
    if (Test-Path -LiteralPath $standalone) {
        Get-ChildItem -LiteralPath $standalone -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne "releases" } |
            ForEach-Object {
                [ordered]@{
                    name = $_.Name
                    mode = if ($_.PSIsContainer) { "directory" } else { "file" }
                    linkType = $_.LinkType
                    target = if ($_.Target) { @($_.Target) } else { @() }
                }
            }
    }
)

$candidatePaths = @(
    "C:\Users\qiaozhu\bin\codex",
    "D:\apps\codex",
    "D:\apps\codex\codex.exe",
    "$env:APPDATA\npm\codex.cmd",
    "$env:APPDATA\npm\node_modules\@openai\codex",
    "$env:APPDATA\npm\node_modules\@openai\codex-win32-x64",
    "$env:ProgramFiles\nodejs\codex.cmd",
    "$env:ProgramFiles\nodejs\node_modules\@openai\codex"
)

$versionOutput = @()
$versionExitCode = $null
$codexCommand = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
if ($codexCommand) {
    $versionOutput = @(& $codexCommand.Source --version 2>&1)
    $versionExitCode = $LASTEXITCODE
}

$result = [ordered]@{
    collectedAt = (Get-Date).ToString("o")
    hostname = [System.Net.Dns]::GetHostName()
    user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    os = [System.Environment]::OSVersion.VersionString
    architecture = $env:PROCESSOR_ARCHITECTURE
    userProfile = $env:USERPROFILE
    localAppData = $env:LOCALAPPDATA
    appData = $env:APPDATA
    codexHomeEnvironment = $env:CODEX_HOME
    resolvedCodexHome = $codexHome
    npm = [ordered]@{
        prefix = $npmPrefix
        root = $npmRoot
        npmVersion = $npmVersion
        nodeVersion = $nodeVersion
        package = $npmPackageJson
        paths = $npmPackageSnapshots
        nativeExecutable = $npmNativeSnapshot
    }
    path = [ordered]@{
        machine = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
        user = [System.Environment]::GetEnvironmentVariable("Path", "User")
        process = $env:Path
    }
    codexCommands = $codexCommands
    versionOutput = $versionOutput
    versionExitCode = $versionExitCode
    codexHomeSnapshot = Get-PathSnapshot -Path $codexHome
    codexHomeEntryCount = $codexHomeEntries.Count
    selectedCodexHomeEntries = $selectedCodexHomeEntries
    configSnapshot = $configSnapshot
    configValues = $configValues
    standaloneSnapshot = Get-PathSnapshot -Path $standalone
    currentSnapshot = Get-PathSnapshot -Path (Join-Path $standalone "current")
    visibleBinSnapshot = Get-PathSnapshot -Path $visibleBin
    standaloneEntries = $standaloneEntries
    releaseEntries = $releaseEntries
    candidatePaths = @($candidatePaths | ForEach-Object { Get-PathSnapshot -Path $_ })
    stagedPackage = $stagedPackageSnapshot
    cDrive = [ordered]@{
        used = if ($disk) { $disk.Used } else { $null }
        free = if ($disk) { $disk.Free } else { $null }
    }
}

$result | ConvertTo-Json -Depth 8
