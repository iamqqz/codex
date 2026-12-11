# Install the Codex fleet tools on local and remote Windows clients.
[CmdletBinding()]
param(
    [ValidateSet("Local", "Wkwj", "P15", "All")]
    [string[]]$Targets = @("All")
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$scriptPath = Join-Path $PSScriptRoot "codex-remote.ps1"
$statusPath = Join-Path $PSScriptRoot "show-codex-fleet-status.ps1"
$launcherRoot = Join-Path $PSScriptRoot "launchers"
$sshExe = (Get-Command ssh.exe -ErrorAction Stop).Source
$scpExe = (Get-Command scp.exe -ErrorAction Stop).Source

if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw "Missing wrapper script: $scriptPath"
}
if (-not (Test-Path -LiteralPath $statusPath)) {
    throw "Missing status script: $statusPath"
}

$sourceHash = (Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256).Hash
$statusHash = (Get-FileHash -LiteralPath $statusPath -Algorithm SHA256).Hash
$targetSet = @($Targets | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
if ($targetSet -contains "all") {
    $targetSet = @("local", "wkwj", "p15")
}

$remoteTargets = @{
    wkwj = @{
        Alias = "wkwj"
        Home = "C:\Users\wj"
    }
    p15 = @{
        Alias = "p15"
        Home = "C:\Users\qiaozhu"
    }
}

function Install-Local {
    $toolsDir = Join-Path $HOME ".codex\tools"
    $binDir = Join-Path $HOME ".local\bin"
    New-Item -ItemType Directory -Force -Path $toolsDir, $binDir | Out-Null
    Copy-Item -LiteralPath $scriptPath -Destination (Join-Path $toolsDir "codex-remote.ps1") -Force
    Copy-Item -LiteralPath $statusPath -Destination (Join-Path $toolsDir "show-codex-fleet-status.ps1") -Force
    Get-ChildItem -LiteralPath $launcherRoot -Filter "*.cmd" |
        Copy-Item -Destination $binDir -Force

    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $parts = @($userPath -split ";" | Where-Object { $_ -and $_ -ne $binDir })
    [Environment]::SetEnvironmentVariable("Path", ((@($binDir) + $parts) -join ";"), "User")

    $installedHash = (Get-FileHash -LiteralPath (Join-Path $toolsDir "codex-remote.ps1") -Algorithm SHA256).Hash
    if ($installedHash -ne $sourceHash) {
        throw "Local wrapper hash mismatch"
    }
    $installedStatusHash = (Get-FileHash `
        -LiteralPath (Join-Path $toolsDir "show-codex-fleet-status.ps1") `
        -Algorithm SHA256).Hash
    if ($installedStatusHash -ne $statusHash) {
        throw "Local status script hash mismatch"
    }
    Write-Output "Local: installed, wrapper=$installedHash status=$installedStatusHash"
}

function Install-Remote {
    param(
        [string]$Name,
        [hashtable]$Target
    )

    $remoteHome = $Target.Home
    $toolsDir = "$remoteHome\.codex\tools"
    $binDir = "$remoteHome\.local\bin"
    $remoteScript = "$toolsDir\codex-remote.ps1"

    $remoteSetup = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path '$toolsDir','$binDir' | Out-Null
`$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
`$parts = @(`$userPath -split ';' | Where-Object { `$_ -and `$_ -ne '$binDir' })
[Environment]::SetEnvironmentVariable('Path', ((@('$binDir') + `$parts) -join ';'), 'User')
"@
    $encodedSetup = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($remoteSetup)
    )
    & $sshExe -n -o BatchMode=yes $Target.Alias `
        powershell.exe -NoProfile -EncodedCommand $encodedSetup
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to prepare remote directories on $Name"
    }

    & $scpExe -O -q -o BatchMode=yes $scriptPath "${Name}:$($remoteScript.Replace('\', '/'))"
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to copy wrapper to $Name"
    }
    $remoteStatus = "$toolsDir\show-codex-fleet-status.ps1"
    & $scpExe -O -q -o BatchMode=yes $statusPath "${Name}:$($remoteStatus.Replace('\', '/'))"
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to copy status script to $Name"
    }

    Get-ChildItem -LiteralPath $launcherRoot -Filter "*.cmd" | ForEach-Object {
        $remotePath = "$binDir\$($_.Name)".Replace("\", "/")
        & $scpExe -O -q -o BatchMode=yes $_.FullName "${Name}:$remotePath"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to copy $($_.Name) to $Name"
        }
    }

    $verifyScript = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$hash = (Get-FileHash -LiteralPath '$remoteScript' -Algorithm SHA256).Hash
`$statusHash = (Get-FileHash -LiteralPath '$remoteStatus' -Algorithm SHA256).Hash
`$required = 'codex-remote.cmd','codex-wkpc.cmd','codex-wkwj.cmd','codex-ct01.cmd','codex-ct02.cmd','codex-fleet.cmd'
foreach (`$name in `$required) {
    if (-not (Test-Path -LiteralPath (Join-Path '$binDir' `$name))) {
        throw "Missing launcher `$name"
    }
}
[ordered]@{ wrapper = `$hash; status = `$statusHash } | ConvertTo-Json -Compress
"@
    $encodedVerify = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($verifyScript)
    )
    $installedJson = (& $sshExe -n -o BatchMode=yes $Target.Alias `
        powershell.exe -NoProfile -EncodedCommand $encodedVerify | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "$Name verification command failed"
    }
    $installed = $installedJson | ConvertFrom-Json
    if ($installed.wrapper -ne $sourceHash -or $installed.status -ne $statusHash) {
        throw "$Name verification failed: $installedJson"
    }
    Write-Output "$Name`: installed, wrapper=$($installed.wrapper) status=$($installed.status)"
}

foreach ($target in $targetSet) {
    if ($target -eq "local") {
        Install-Local
        continue
    }
    if (-not $remoteTargets.ContainsKey($target)) {
        throw "Unknown target: $target"
    }
    Install-Remote -Name $target -Target $remoteTargets[$target]
}
