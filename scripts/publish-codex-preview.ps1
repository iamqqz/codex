[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ManifestPath,
    [ValidatePattern('^[a-z][a-z0-9-]*$')]
    [string]$Name = "codexp",
    [string]$InstallRoot,
    [switch]$NoPathUpdate,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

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

function Get-ManifestValue {
    param(
        [psobject]$Manifest,
        [string]$Field
    )
    $property = $Manifest.PSObject.Properties[$Field]
    if ($null -eq $property -or [string]::IsNullOrWhiteSpace([string]$property.Value)) {
        throw "Deployment manifest is missing required field: $Field"
    }
    return [string]$property.Value
}

function Get-NormalizedPath {
    param([string]$Path)
    $value = $Path.Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($value)) {
        return ""
    }
    try {
        return [System.IO.Path]::GetFullPath($value).TrimEnd("\", "/")
    } catch {
        return $value.TrimEnd("\", "/")
    }
}

function Set-PathFirst {
    param(
        [string]$PathValue,
        [string]$Entry
    )
    $withoutEntry = Remove-PathEntry -PathValue $PathValue -Entry $Entry
    if ([string]::IsNullOrWhiteSpace($withoutEntry)) {
        return $Entry
    }
    return "$Entry;$withoutEntry"
}

function Remove-PathEntry {
    param(
        [string]$PathValue,
        [string]$Entry
    )
    $normalizedEntry = Get-NormalizedPath -Path $Entry
    $remaining = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($PathValue)) {
        foreach ($candidate in @($PathValue -split ";")) {
            if (-not [string]::Equals(
                    (Get-NormalizedPath -Path $candidate),
                    $normalizedEntry,
                    [System.StringComparison]::OrdinalIgnoreCase)) {
                $remaining.Add($candidate)
            }
        }
    }
    return $remaining.ToArray() -join ";"
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
    throw "Deployment manifest not found: $ManifestPath"
}
$manifest = Get-Content -Raw -LiteralPath $ManifestPath -Encoding UTF8 | ConvertFrom-Json
$releaseName = Get-ManifestValue -Manifest $manifest -Field "releaseName"
$packageZip = Get-ManifestValue -Manifest $manifest -Field "packageZip"
$expectedPackageVersion = Get-ManifestValue -Manifest $manifest -Field "packageVersion"
$expectedCodexVersion = Get-ManifestValue -Manifest $manifest -Field "codexVersion"
$expectedExecServerVersion = Get-ManifestValue -Manifest $manifest -Field "execServerVersion"
$expectedPackageHash = Get-ManifestValue -Manifest $manifest -Field "packageSha256"
$expectedCodexHash = Get-ManifestValue -Manifest $manifest -Field "codexSha256"
$expectedExecServerHash = Get-ManifestValue -Manifest $manifest -Field "execServerSha256"

if ([System.IO.Path]::GetFileName($releaseName) -ne $releaseName -or
    $releaseName -in @(".", "..")) {
    throw "Invalid release name in manifest: $releaseName"
}
if (-not (Test-Path -LiteralPath $packageZip -PathType Leaf)) {
    throw "Package not found: $packageZip"
}

if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
    $localPrograms = Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "Programs\OpenAI\Codex"
    $InstallRoot = Join-Path $localPrograms "previews\$Name"
}
$InstallRoot = [System.IO.Path]::GetFullPath($InstallRoot)
$releases = Join-Path $InstallRoot "releases"
$current = Join-Path $InstallRoot "current"
$release = Join-Path $releases $releaseName
$commandDir = Join-Path $InstallRoot "bin"
$command = Join-Path $commandDir "$Name.exe"
$launcher = Join-Path $current "bin\$Name.exe"
$legacyPathEntry = Join-Path $current "bin"
$pathEntry = $commandDir
$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$extractRoot = Join-Path $InstallRoot (".extract-$Name-$releaseName-$PID-" + [guid]::NewGuid().ToString("N"))
$dryRunRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-preview-$Name-$PID-" + [guid]::NewGuid().ToString("N"))
$backupCurrent = Join-Path $InstallRoot "current.before-$Name-$releaseName-$timestamp"
$backupCommand = Join-Path $InstallRoot "$Name.before-$releaseName-$timestamp.exe"
$previousCurrent = $null
$previousCommand = $null
$currentCommitted = $false
$commandChanged = $false
$pathChanged = $false
$oldUserPath = $null
$completed = $false

if (Test-Path -LiteralPath $current) {
    $currentItem = Get-Item -LiteralPath $current -Force
    if ($currentItem.LinkType -ne "Junction") {
        throw "Refusing to replace non-junction preview current path: $current"
    }
}

Write-Step "Verifying preview package"
Assert-Sha256 -Path $packageZip -Expected $expectedPackageHash -Description "Package archive"

try {
    if ($DryRun) {
        $inspectRoot = $dryRunRoot
        New-Item -ItemType Directory -Path $inspectRoot | Out-Null
    } else {
        New-Item -ItemType Directory -Force -Path $releases | Out-Null
        $inspectRoot = $extractRoot
        New-Item -ItemType Directory -Path $inspectRoot | Out-Null
    }

    tar.exe -xf $packageZip -C $inspectRoot
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to extract preview package: $packageZip"
    }

    $inspectCodex = Join-Path $inspectRoot "bin\codex.exe"
    $inspectExecServer = Join-Path $inspectRoot "bin\codex-exec-server.exe"
    $inspectLauncher = Join-Path $inspectRoot "bin\$Name.exe"
    $inspectPackageJson = Join-Path $inspectRoot "codex-package.json"
    $inspectProvenance = Join-Path $inspectRoot "BUILD_PROVENANCE.json"
    foreach ($requiredPath in @(
        $inspectCodex,
        $inspectExecServer,
        $inspectPackageJson,
        $inspectProvenance
    )) {
        if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
            throw "Package is missing required file: $requiredPath"
        }
    }

    Assert-Sha256 -Path $inspectCodex -Expected $expectedCodexHash -Description "codex.exe"
    Assert-Sha256 -Path $inspectExecServer -Expected $expectedExecServerHash -Description "codex-exec-server.exe"
    Assert-Version -Executable $inspectCodex -ExpectedVersion $expectedCodexVersion
    Assert-Version -Executable $inspectExecServer -ExpectedVersion $expectedExecServerVersion

    $packageMetadata = Get-Content -Raw -LiteralPath $inspectPackageJson -Encoding UTF8 | ConvertFrom-Json
    if ($packageMetadata.version -ne $expectedPackageVersion) {
        throw "Package metadata version mismatch: $($packageMetadata.version)"
    }
    $provenance = Get-Content -Raw -LiteralPath $inspectProvenance -Encoding UTF8 | ConvertFrom-Json
    if ($provenance.packageVersion -ne $expectedPackageVersion) {
        throw "Provenance package version mismatch: $($provenance.packageVersion)"
    }
    if ($provenance.codexSha256 -ne $expectedCodexHash) {
        throw "Provenance codex hash mismatch: $($provenance.codexSha256)"
    }
    if ($provenance.execServerSha256 -ne $expectedExecServerHash) {
        throw "Provenance exec-server hash mismatch: $($provenance.execServerSha256)"
    }

    if (-not (Test-Path -LiteralPath $inspectLauncher -PathType Leaf)) {
        New-Item -ItemType HardLink -Path $inspectLauncher -Target $inspectCodex | Out-Null
    }
    Assert-Sha256 -Path $inspectLauncher -Expected $expectedCodexHash -Description "$Name.exe"
    Assert-Version -Executable $inspectLauncher -ExpectedVersion $expectedCodexVersion

    if ($DryRun) {
        Write-Step "Would publish preview $Name"
        Write-Step "Install root: $InstallRoot"
        Write-Step "Release: $release"
        Write-Step "Command: $command"
        Write-Step "PATH entry: $pathEntry"
        Write-Step "Dry run complete"
        return
    }

    if (Test-Path -LiteralPath $release) {
        $releaseItem = Get-Item -LiteralPath $release -Force
        if (-not $releaseItem.PSIsContainer) {
            throw "Preview release path is not a directory: $release"
        }
        $releaseCodex = Join-Path $release "bin\codex.exe"
        $releaseExecServer = Join-Path $release "bin\codex-exec-server.exe"
        $releaseLauncher = Join-Path $release "bin\$Name.exe"
        Assert-Sha256 -Path $releaseCodex -Expected $expectedCodexHash -Description "Existing preview codex.exe"
        Assert-Sha256 -Path $releaseExecServer -Expected $expectedExecServerHash -Description "Existing preview codex-exec-server.exe"
        if (-not (Test-Path -LiteralPath $releaseLauncher -PathType Leaf)) {
            New-Item -ItemType HardLink -Path $releaseLauncher -Target $releaseCodex | Out-Null
        }
        Assert-Sha256 -Path $releaseLauncher -Expected $expectedCodexHash -Description "Existing preview $Name.exe"
        Remove-Item -LiteralPath $inspectRoot -Recurse -Force
    } else {
        Move-Item -LiteralPath $inspectRoot -Destination $release
    }

    $releaseCodex = Join-Path $release "bin\codex.exe"
    $releaseExecServer = Join-Path $release "bin\codex-exec-server.exe"
    $releaseLauncher = Join-Path $release "bin\$Name.exe"
    Assert-Sha256 -Path $releaseCodex -Expected $expectedCodexHash -Description "Preview codex.exe"
    Assert-Sha256 -Path $releaseExecServer -Expected $expectedExecServerHash -Description "Preview codex-exec-server.exe"
    Assert-Sha256 -Path $releaseLauncher -Expected $expectedCodexHash -Description "Preview $Name.exe"
    Assert-Version -Executable $releaseLauncher -ExpectedVersion $expectedCodexVersion

    New-Item -ItemType Directory -Force -Path $commandDir | Out-Null
    $commandMatches = $false
    if (Test-Path -LiteralPath $command) {
        $commandItem = Get-Item -LiteralPath $command -Force
        if ($commandItem.PSIsContainer) {
            throw "Preview command path is not a file: $command"
        }
        try {
            $commandMatches = (Get-Sha256 -Path $command) -eq $expectedCodexHash
        } catch {
            $commandMatches = $false
        }
    }
    if (-not $commandMatches) {
        if (Test-Path -LiteralPath $backupCommand) {
            throw "Preview command backup path already exists: $backupCommand"
        }
        if (Test-Path -LiteralPath $command) {
            Move-Item -LiteralPath $command -Destination $backupCommand
            $previousCommand = $backupCommand
            $commandChanged = $true
        }
        New-Item -ItemType HardLink -Path $command -Target $releaseCodex | Out-Null
        $commandChanged = $true
    }
    Assert-Sha256 -Path $command -Expected $expectedCodexHash -Description "Preview command $Name.exe"
    Assert-Version -Executable $command -ExpectedVersion $expectedCodexVersion

    $currentTarget = $null
    $hasCurrent = Test-Path -LiteralPath $current
    if ($hasCurrent) {
        $currentItem = Get-Item -LiteralPath $current -Force
        $currentTarget = [string](@($currentItem.Target)[0])
    }

    if (-not $hasCurrent -or
        -not [string]::Equals(
            (Get-NormalizedPath -Path $currentTarget),
            (Get-NormalizedPath -Path $release),
            [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($hasCurrent) {
            if (Test-Path -LiteralPath $backupCurrent) {
                throw "Preview backup path already exists: $backupCurrent"
            }
            Rename-Item -LiteralPath $current -NewName (Split-Path -Leaf $backupCurrent)
            $previousCurrent = $backupCurrent
        }
        try {
            New-Item -ItemType Junction -Path $current -Target $release | Out-Null
            $currentCommitted = $true
        } catch {
            if ($null -ne $previousCurrent -and (Test-Path -LiteralPath $previousCurrent)) {
                Rename-Item -LiteralPath $previousCurrent -NewName "current"
            }
            throw
        }
    }

    $resolvedCurrent = Get-Item -LiteralPath $current -Force
    if ($resolvedCurrent.LinkType -ne "Junction" -or
        -not [string]::Equals(
            (Get-NormalizedPath -Path ([string](@($resolvedCurrent.Target)[0]))),
            (Get-NormalizedPath -Path $release),
            [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Preview current junction does not point to $release."
    }

    if (-not $NoPathUpdate) {
        $oldUserPath = [Environment]::GetEnvironmentVariable("Path", "User")
        $newUserPath = Set-PathFirst `
            -PathValue (Remove-PathEntry -PathValue $oldUserPath -Entry $legacyPathEntry) `
            -Entry $pathEntry
        if ($newUserPath -cne $oldUserPath) {
            [Environment]::SetEnvironmentVariable("Path", $newUserPath, "User")
            $pathChanged = $true
        }
        $env:Path = Set-PathFirst `
            -PathValue (Remove-PathEntry -PathValue $env:Path -Entry $legacyPathEntry) `
            -Entry $pathEntry

        $resolvedCommand = Get-Command -Name "$Name.exe" -CommandType Application -ErrorAction Stop |
            Select-Object -First 1
        Assert-Version -Executable $resolvedCommand.Source -ExpectedVersion $expectedCodexVersion
        if (-not [string]::Equals(
                (Get-NormalizedPath -Path $resolvedCommand.Source),
                (Get-NormalizedPath -Path $command),
                [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Preview command resolves to an unexpected path: $($resolvedCommand.Source)"
        }
        Write-Step "Command: $($resolvedCommand.Source)"
    } else {
        Assert-Version -Executable $command -ExpectedVersion $expectedCodexVersion
        Write-Step "Command: $command"
    }

    $deployment = [ordered]@{
        publishedAt = (Get-Date).ToString("o")
        previewName = $Name
        installRoot = $InstallRoot
        release = $release
        current = $current
        command = $command
        releaseCommand = $launcher
        pathEntry = $pathEntry
        legacyPathEntry = $legacyPathEntry
        pathUpdated = [bool](-not $NoPathUpdate)
        packageZip = $packageZip
        packageSha256 = $expectedPackageHash
        packageVersion = $expectedPackageVersion
        codexVersion = $expectedCodexVersion
        codexSha256 = $expectedCodexHash
        execServerSha256 = $expectedExecServerHash
        previousCurrent = $previousCurrent
        previousCommand = $previousCommand
        sourceCommit = [string]$provenance.sourceCommit
        baseTag = [string]$provenance.baseTag
    }
    $deployments = Join-Path $InstallRoot "deployments"
    New-Item -ItemType Directory -Force -Path $deployments | Out-Null
    $recordPath = Join-Path $deployments "$Name-$releaseName-$timestamp.json"
    Write-Utf8NoBom -Path $recordPath -Content ($deployment | ConvertTo-Json -Depth 5)
    Write-Utf8NoBom -Path (Join-Path $InstallRoot "current.json") -Content ($deployment | ConvertTo-Json -Depth 5)

    $completed = $true
    Write-Step "Local preview published"
    Write-Step "Preview: $Name"
    Write-Step "Release: $release"
    Write-Step "Deployment record: $recordPath"
    if ($null -ne $previousCurrent) {
        Write-Step "Previous current: $previousCurrent"
    }
} catch {
    if ($commandChanged) {
        if (Test-Path -LiteralPath $command) {
            Remove-Item -LiteralPath $command -Force
        }
        if ($null -ne $previousCommand -and (Test-Path -LiteralPath $previousCommand)) {
            Move-Item -LiteralPath $previousCommand -Destination $command
        }
    }
    if ($currentCommitted) {
        if (Test-Path -LiteralPath $current) {
            Remove-Item -LiteralPath $current -Force
        }
        if ($null -ne $previousCurrent -and (Test-Path -LiteralPath $previousCurrent)) {
            Rename-Item -LiteralPath $previousCurrent -NewName "current"
        }
    }
    if ($pathChanged) {
        [Environment]::SetEnvironmentVariable("Path", $oldUserPath, "User")
    }
    throw
} finally {
    if (-not $completed) {
        if ($DryRun -and (Test-Path -LiteralPath $dryRunRoot)) {
            Remove-Item -LiteralPath $dryRunRoot -Recurse -Force -ErrorAction SilentlyContinue
        } elseif (-not $DryRun -and (Test-Path -LiteralPath $extractRoot)) {
            Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
