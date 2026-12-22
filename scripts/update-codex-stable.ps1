[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version,
    [string]$UpstreamRemote = "upstream",
    [string]$ForbiddenRef = "origin/custom/integration",
    [string]$FeatureName = "elevatedutf8-bashguard-vimime-imestatus",
    [ValidateRange(1, 999)]
    [int]$BuildNumber = 1,
    [ValidateSet("release", "quick-release")]
    [string]$Profile = "release",
    [ValidateSet("P15", "Wkpc")]
    [string[]]$DeployTargets = @(),
    [ValidatePattern('^[a-z][a-z0-9-]*$')]
    [string]$PreviewName = "codexp",
    [string]$RemoteHost = "10.126.126.2",
    [string]$RemoteUser = "qiaozhu",
    [ValidateRange(1, 65535)]
    [int]$RemotePort = 22,
    [string]$RemoteDirectory = "E:\entrust\mypc\codex",
    [string]$KnownHosts = "",
    [switch]$SkipDeploy,
    [switch]$SkipPreview,
    [switch]$Offline,
    [switch]$Resume,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$distRoot = Join-Path $repoRoot "dist"
$opsRoot = Join-Path $distRoot "ops"
$statePath = Join-Path $opsRoot "update-stable-$Version.state.json"
$branchName = "custom/main"
$tagName = "rust-v$Version"
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"

New-Item -ItemType Directory -Force -Path $distRoot, $opsRoot | Out-Null

function Write-Step {
    param([string]$Message)
    Write-Host "==> $Message"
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

function Invoke-Git {
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments,
        [switch]$AllowFailure
    )
    $output = & git.exe -C $repoRoot @Arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0 -and -not $AllowFailure) {
        throw "git $($Arguments -join ' ') failed with exit code $exitCode.`n$($output -join "`n")"
    }
    [pscustomobject]@{
        ExitCode = $exitCode
        Output = @($output)
    }
}

function Invoke-GitScalar {
    param([string[]]$Arguments)
    $result = Invoke-Git -Arguments $Arguments
    if ($result.Output.Count -ne 1) {
        throw "git $($Arguments -join ' ') returned $($result.Output.Count) lines, expected one."
    }
    return ([string]$result.Output[0]).Trim()
}

function Test-GitAncestor {
    param(
        [string]$Ancestor,
        [string]$Descendant
    )
    $result = Invoke-Git -Arguments @("merge-base", "--is-ancestor", $Ancestor, $Descendant) -AllowFailure
    switch ($result.ExitCode) {
        0 { return $true }
        1 { return $false }
        default { throw "git merge-base failed with exit code $($result.ExitCode)." }
    }
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Get-WorktreeChanges {
    $result = Invoke-Git -Arguments @("status", "--porcelain", "--untracked-files=all")
    return @($result.Output)
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Save-State {
    param([string]$Phase)
    [ordered]@{
        schemaVersion = 1
        phase = $Phase
        version = $Version
        branch = $branchName
        tag = $tagName
        upstreamRemote = $UpstreamRemote
        forbiddenRef = $ForbiddenRef
        featureName = $FeatureName
        buildNumber = $BuildNumber
        profile = $Profile
        previewName = $PreviewName
        skipPreview = [bool]$SkipPreview
        deployTargets = @($DeployTargets)
        offline = [bool]$Offline
        savedAt = (Get-Date).ToString("o")
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $statePath -Encoding UTF8
}

function Assert-CleanWorktree {
    $changes = @(Get-WorktreeChanges)
    if ($changes.Count -ne 0) {
        throw "The worktree must be clean before starting or resuming update automation.`n$($changes -join "`n")"
    }
}

function Set-WorkspaceVersion {
    $manifest = Join-Path $repoRoot "codex-rs\Cargo.toml"
    $content = Get-Content -Raw -LiteralPath $manifest
    $pattern = [regex]::new('(?m)(^\[workspace\.package\]\s+version\s*=\s*")([^"]+)(")')
    if (-not $pattern.IsMatch($content)) {
        throw "Failed to update workspace version in $manifest."
    }
    $updated = $pattern.Replace($content, "`${1}$Version`${3}", 1)
    Write-Utf8NoBom -Path $manifest -Content $updated
}

function Set-CliVersion {
    $manifest = Join-Path $repoRoot "codex-rs\cli\Cargo.toml"
    $content = Get-Content -Raw -LiteralPath $manifest
    $cliVersion = "$Version-$FeatureName.qqz.$BuildNumber"
    if ($content -match '(?m)^version\.workspace\s*=\s*true\s*$') {
        $pattern = [regex]::new('(?m)^version\.workspace\s*=\s*true\s*$')
        $updated = $pattern.Replace($content, "version = `"$cliVersion`"", 1)
    } else {
        $pattern = [regex]::new('(?m)(^version\s*=\s*")([^"]+)(")')
        if (-not $pattern.IsMatch($content)) {
            throw "Failed to update codex-cli version in $manifest."
        }
        $updated = $pattern.Replace($content, "`${1}$cliVersion`${3}", 1)
    }
    Write-Utf8NoBom -Path $manifest -Content $updated
}

function Update-CargoLock {
    $cargoExe = Join-Path $repoRoot "codex-rs\target\rust-toolchain\rustup\toolchains\1.99.1-x86_64-pc-windows-msvc\bin\cargo.exe"
    $rustcExe = Join-Path (Split-Path -Parent $cargoExe) "rustc.exe"
    if (-not (Test-Path -LiteralPath $cargoExe -PathType Leaf)) {
        throw "Cargo executable not found: $cargoExe"
    }
    $oldRustc = $env:RUSTC
    $oldCargoHome = $env:CARGO_HOME
    $oldTmp = $env:TMP
    $oldTemp = $env:TEMP
    $buildTempRoot = Join-Path $repoRoot "dist\ops\temp"
    New-Item -ItemType Directory -Force -Path $buildTempRoot | Out-Null
    Remove-StaleReleaseTemp -TempRoot $buildTempRoot
    $buildTemp = Join-Path $buildTempRoot ("cargo-metadata-" + $PID + "-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $buildTemp | Out-Null
    try {
        $env:RUSTC = $rustcExe
        $env:CARGO_HOME = Join-Path $repoRoot "codex-rs\target-cargo-home"
        $env:CARGO_NET_GIT_FETCH_WITH_CLI = "true"
        $env:TMP = $buildTemp
        $env:TEMP = $buildTemp
        $arguments = @("metadata", "--format-version", "1")
        if ($Offline) {
            $arguments = @("metadata", "--offline", "--format-version", "1")
        }
        Push-Location (Join-Path $repoRoot "codex-rs")
        try {
            & $cargoExe @arguments | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "cargo metadata failed with exit code $LASTEXITCODE."
            }
        } finally {
            Pop-Location
        }
    } finally {
        $env:RUSTC = $oldRustc
        $env:CARGO_HOME = $oldCargoHome
        $env:TMP = $oldTmp
        $env:TEMP = $oldTemp
        if (Test-Path -LiteralPath $buildTemp) {
            Remove-Item -LiteralPath $buildTemp -Recurse -Force
        }
    }
}

function Commit-ReleasePreparation {
    $allowed = @(
        "codex-rs/Cargo.lock",
        "codex-rs/Cargo.toml",
        "codex-rs/cli/Cargo.toml"
    )
    $changed = @(
        (Invoke-Git -Arguments @("diff", "--name-only", "HEAD")).Output |
            ForEach-Object { ([string]$_).Replace("\", "/") }
    )
    $unexpected = @($changed | Where-Object { $allowed -notcontains $_ })
    if ($unexpected.Count -ne 0) {
        throw "Unexpected files changed during release preparation:`n$($unexpected -join "`n")"
    }
    if ($changed.Count -eq 0) {
        return
    }
    Invoke-Git -Arguments (@("add", "--") + $changed) | Out-Null
    Invoke-Git -Arguments @(
        "commit",
        "-m",
        "Prepare Codex qqz $Version build $BuildNumber"
    ) | Out-Null
}

function Prepare-BasePackage {
    $baseName = "codex-qqz-stable-$Version-$baseShort-full.zip"
    $basePackage = Join-Path $distRoot $baseName
    $tarball = Join-Path $distRoot "openai-codex-$Version-win32-x64.tgz"

    if (-not (Test-Path -LiteralPath $tarball -PathType Leaf)) {
        if ($Offline) {
            throw "Official package archive is missing and Offline was requested: $tarball"
        }
        Write-Step "Downloading official Windows x64 package $Version"
        $npmCache = Join-Path $distRoot ".npm-cache"
        $result = & npm.cmd --cache $npmCache pack "@openai/codex@$Version-win32-x64" --pack-destination $distRoot --json
        if ($LASTEXITCODE -ne 0) {
            throw "npm pack failed with exit code $LASTEXITCODE."
        }
        if (-not (Test-Path -LiteralPath $tarball -PathType Leaf)) {
            throw "npm pack did not produce the expected archive: $tarball"
        }
    }

    $extractRoot = Join-Path $distRoot (".base-extract-$Version-$PID")
    $zipStaging = Join-Path $distRoot (".base-package-$Version-$PID.zip")
    New-Item -ItemType Directory -Path $extractRoot | Out-Null
    try {
        tar.exe -xf $tarball -C $extractRoot
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to extract official package archive: $tarball"
        }
        $vendor = Join-Path $extractRoot "package\vendor\x86_64-pc-windows-msvc"
        $metadataPath = Join-Path $vendor "codex-package.json"
        if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) {
            throw "Official package is missing codex-package.json: $vendor"
        }
        $metadata = Get-Content -Raw -LiteralPath $metadataPath | ConvertFrom-Json
        if ($metadata.version -ne $Version) {
            throw "Official package version mismatch: expected $Version, got $($metadata.version)."
        }
        Compress-Archive -Path (Join-Path $vendor "*") -DestinationPath $zipStaging -CompressionLevel Optimal
        Remove-Item -LiteralPath $basePackage -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $zipStaging -Destination $basePackage
    } finally {
        if (Test-Path -LiteralPath $extractRoot) {
            Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $zipStaging) {
            Remove-Item -LiteralPath $zipStaging -Force -ErrorAction SilentlyContinue
        }
    }

    return [pscustomobject]@{
        Path = $basePackage
        Sha256 = Get-Sha256 -Path $basePackage
    }
}

function Invoke-LocalDeploy {
    param(
        [string]$ManifestFile,
        [string]$DeployScript
    )
    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $DeployScript,
        "-ManifestPath", $ManifestFile
    )
    if ($DryRun) {
        $arguments += "-DryRun"
    }
    & powershell.exe @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Local P15 deployment failed with exit code $LASTEXITCODE."
    }
}

function Invoke-WkpcDeploy {
    param(
        [string]$PackageZip,
        [string]$DeployScript,
        [string]$RemoteManifestFile,
        [string]$RemoteHost,
        [string]$RemoteUser,
        [int]$RemotePort,
        [string]$RemoteDirectory,
        [string]$KnownHosts
    )
    $sshCommon = @(
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=10",
        "-o", "StrictHostKeyChecking=accept-new"
    )
    if (-not [string]::IsNullOrWhiteSpace($KnownHosts)) {
        $sshCommon += @("-o", "UserKnownHostsFile=$KnownHosts")
    }

    Write-Step "Ensuring remote release directory"
    $remoteDirectoryLiteral = $RemoteDirectory.Replace("'", "''")
    $ensureRemoteDirectory = @"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "New-Item -ItemType Directory -Force -Path '$remoteDirectoryLiteral' | Out-Null"
"@.Trim()
    $sshPort = if ($RemotePort -eq 22) { @() } else { @("-p", [string]$RemotePort) }
    & ssh.exe @sshPort @sshCommon -l $RemoteUser $RemoteHost $ensureRemoteDirectory
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to create remote release directory: $RemoteDirectory"
    }

    Write-Step "Uploading release assets to wkpc"
    $scpPort = if ($RemotePort -eq 22) { @() } else { @("-P", [string]$RemotePort) }
    & scp.exe @scpPort @sshCommon $PackageZip $DeployScript $RemoteManifestFile "${RemoteUser}@${RemoteHost}:$RemoteDirectory/"
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to upload release assets to wkpc."
    }

    $remoteDeployScript = Join-Path $RemoteDirectory "deploy-codex-release.ps1"
    $remoteManifest = Join-Path $RemoteDirectory (Split-Path -Leaf $RemoteManifestFile)
    $dryRunArgument = if ($DryRun) { " -DryRun" } else { "" }
    $remoteCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$remoteDeployScript`" -ManifestPath `"$remoteManifest`"$dryRunArgument"
    Write-Step "Deploying release on wkpc"
    & ssh.exe @sshPort @sshCommon -l $RemoteUser $RemoteHost $remoteCommand
    if ($LASTEXITCODE -ne 0) {
        throw "Remote wkpc deployment failed with exit code $LASTEXITCODE."
    }
}

Push-Location $repoRoot
try {
    if ($Resume) {
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            throw "Resume state not found: $statePath"
        }
        $state = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
        if ($state.version -ne $Version -or $state.branch -ne $branchName) {
            throw "Resume state does not match version $Version / branch $branchName."
        }
    } else {
        Assert-CleanWorktree
    }

    Write-Step "Fetching $tagName from $UpstreamRemote"
    Invoke-Git -Arguments @("fetch", $UpstreamRemote, "tag", $tagName) | Out-Null
    $tagCommit = Invoke-GitScalar -Arguments @("rev-parse", "$tagName^{}")

    $currentBranch = Invoke-GitScalar -Arguments @("rev-parse", "--abbrev-ref", "HEAD")
    $branchExists = (Invoke-Git -Arguments @("show-ref", "--verify", "--quiet", "refs/heads/$branchName") -AllowFailure).ExitCode -eq 0
    if (-not $branchExists) {
        Write-Step "Creating $branchName from $currentBranch"
        Invoke-Git -Arguments @("switch", "-c", $branchName) | Out-Null
    } elseif ($currentBranch -ne $branchName) {
        Write-Step "Switching to $branchName"
        Invoke-Git -Arguments @("switch", $branchName) | Out-Null
    }

    $mergeHead = Invoke-GitScalar -Arguments @("rev-parse", "--git-path", "MERGE_HEAD")
    if (-not [System.IO.Path]::IsPathRooted($mergeHead)) {
        $mergeHead = Join-Path $repoRoot $mergeHead
    }
    if ($Resume -and (Test-Path -LiteralPath $mergeHead)) {
        $unmerged = @((Invoke-Git -Arguments @("diff", "--name-only", "--diff-filter=U")).Output)
        if ($unmerged.Count -ne 0) {
            throw "Merge conflicts remain. Resolve and stage them first:`n$($unmerged -join "`n")"
        }
        Write-Step "Committing manually resolved merge"
        Invoke-Git -Arguments @("commit", "--no-edit") | Out-Null
    }

    $source = Invoke-GitScalar -Arguments @("rev-parse", "HEAD")
    if (-not (Test-GitAncestor -Ancestor $tagCommit -Descendant $source)) {
        Write-Step "Merging $tagName"
        $merge = Invoke-Git -Arguments @(
            "merge",
            "--no-ff",
            $tagName,
            "-m",
            "Merge $tagName into $branchName"
        ) -AllowFailure
        if ($merge.ExitCode -ne 0) {
            $unmerged = @((Invoke-Git -Arguments @("diff", "--name-only", "--diff-filter=U")).Output)
            if ($unmerged.Count -ne 0) {
                Save-State -Phase "merge_conflicts"
                Write-Host ""
                Write-Warning "Merge stopped for manual conflict resolution."
                Write-Host "Conflicted files:"
                $unmerged | ForEach-Object { Write-Host "  $_" }
                Write-Host ""
                Write-Host "Resolve the files, run 'git add -- <files>', then rerun:"
                Write-Host "  $($MyInvocation.MyCommand.Path) -Version $Version -Resume"
                exit 2
            }
            throw "git merge failed with exit code $($merge.ExitCode).`n$($merge.Output -join "`n")"
        }
    }

    Assert-CleanWorktree
    Write-Step "Preparing custom version metadata"
    $workspaceManifest = Join-Path $repoRoot "codex-rs\Cargo.toml"
    $currentWorkspaceVersion = [regex]::Match(
        (Get-Content -Raw -LiteralPath $workspaceManifest),
        '(?m)^\[workspace\.package\]\s+version\s*=\s*"([^"]+)"'
    ).Groups[1].Value
    if ([string]::IsNullOrWhiteSpace($currentWorkspaceVersion)) {
        throw "Could not read the current workspace version from $workspaceManifest."
    }
    if ($currentWorkspaceVersion -ne $Version) {
        Write-Step "Clearing build caches from the previous upstream version"
        & pwsh.exe -NoProfile -File (Join-Path $PSScriptRoot "clean-codex-build-caches.ps1")
        if ($LASTEXITCODE -ne 0) {
            throw "Build-cache cleanup failed with exit code $LASTEXITCODE."
        }
    }
    Set-WorkspaceVersion
    Set-CliVersion
    Update-CargoLock
    Commit-ReleasePreparation
    Assert-CleanWorktree

    $baseShort = Invoke-GitScalar -Arguments @("rev-parse", "--short=8", "$tagName^{}")
    $sourceCommit = Invoke-GitScalar -Arguments @("rev-parse", "HEAD")
    $cliVersion = "$Version-$FeatureName.qqz.$BuildNumber"
    $packageVersion = "$Version-stable.$baseShort.$FeatureName.qqz.$BuildNumber"
    $packageDate = Get-Date -Format "yyyyMMdd"
    $outputPackage = Join-Path $distRoot "codex-qqz-$Version-qqz$BuildNumber-$packageDate.zip"
    $releaseName = "codex-qqz-$Version-qqz$BuildNumber-$packageDate"
    $basePackage = Prepare-BasePackage
    $deployScript = Join-Path $PSScriptRoot "deploy-codex-release.ps1"

    Write-Step "Building stable package"
    $buildArguments = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", (Join-Path $PSScriptRoot "build-codex-stable-release.ps1"),
        "-RepoRoot", $repoRoot,
        "-UpstreamVersion", $Version,
        "-ExpectedBranch", $branchName,
        "-BaseTag", $tagName,
        "-ForbiddenRef", $ForbiddenRef,
        "-FeatureName", $FeatureName,
        "-BuildNumber", [string]$BuildNumber,
        "-PackageVersion", $packageVersion,
        "-CliPackageVersion", $cliVersion,
        "-BasePackage", $basePackage.Path,
        "-ExpectedBaseHash", $basePackage.Sha256,
        "-OutputPackage", $outputPackage,
        "-Profile", $Profile
    )
    if ($Offline) {
        $buildArguments += "-Offline"
    }
    & powershell.exe @buildArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Stable package build failed with exit code $LASTEXITCODE."
    }

    $provenancePath = "$outputPackage.provenance.json"
    if (-not (Test-Path -LiteralPath $provenancePath -PathType Leaf)) {
        throw "Build provenance not found: $provenancePath"
    }
    $provenance = Get-Content -Raw -LiteralPath $provenancePath | ConvertFrom-Json
    $manifest = [ordered]@{
        schemaVersion = 1
        releaseName = $releaseName
        packageZip = (Resolve-Path -LiteralPath $outputPackage).Path
        packageVersion = $packageVersion
        codexVersion = $cliVersion
        execServerVersion = $Version
        packageSha256 = $provenance.packageSha256
        codexSha256 = $provenance.codexSha256
        execServerSha256 = $provenance.execServerSha256
        sourceCommit = $provenance.sourceCommit
        baseTag = $tagName
    }
    $localManifest = Join-Path $opsRoot "deploy-$releaseName.json"
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $localManifest -Encoding UTF8

    if (-not $SkipPreview) {
        Write-Step "Publishing local preview $PreviewName"
        & pwsh.exe -NoProfile -File (Join-Path $PSScriptRoot "publish-codex-preview.ps1") `
            -ManifestPath $localManifest `
            -Name $PreviewName
        if ($LASTEXITCODE -ne 0) {
            throw "Local preview publication failed with exit code $LASTEXITCODE."
        }
    }

    if (-not $SkipDeploy -and $DeployTargets.Count -gt 0) {
        if ($DeployTargets -contains "P15") {
            Write-Step "Deploying to P15"
            Invoke-LocalDeploy -ManifestFile $localManifest -DeployScript $deployScript
        }
        if ($DeployTargets -contains "Wkpc") {
            $resolvedKnownHosts = if ([string]::IsNullOrWhiteSpace($KnownHosts)) {
                Join-Path $opsRoot "wkpc-known_hosts"
            } else {
                $KnownHosts
            }
            $remoteManifest = Join-Path $opsRoot "deploy-$releaseName.wkpc.json"
            $remoteManifestData = [ordered]@{}
            foreach ($key in $manifest.Keys) {
                $remoteManifestData[$key] = $manifest[$key]
            }
            $remoteManifestData.packageZip = Join-Path $RemoteDirectory (Split-Path -Leaf $outputPackage)
            $remoteManifestData | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $remoteManifest -Encoding UTF8
            Invoke-WkpcDeploy `
                -PackageZip $outputPackage `
                -DeployScript $deployScript `
                -RemoteManifestFile $remoteManifest `
                -RemoteHost $RemoteHost `
                -RemoteUser $RemoteUser `
                -RemotePort $RemotePort `
                -RemoteDirectory $RemoteDirectory `
                -KnownHosts $resolvedKnownHosts
        }
    }

    [ordered]@{
        completedAt = (Get-Date).ToString("o")
        version = $Version
        branch = $branchName
        sourceCommit = $sourceCommit
        package = $outputPackage
        packageSha256 = $provenance.packageSha256
        previewName = if ($SkipPreview) { $null } else { $PreviewName }
        deployTargets = @($DeployTargets | Where-Object { -not $SkipDeploy })
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $opsRoot "update-stable-$Version.complete.json") -Encoding UTF8
    if (Test-Path -LiteralPath $statePath) {
        Remove-Item -LiteralPath $statePath -Force
    }

    Write-Step "Update complete"
    Write-Step "Branch: $branchName"
    Write-Step "Package: $outputPackage"
    Write-Step "SHA-256: $($provenance.packageSha256)"
} finally {
    Pop-Location
}
