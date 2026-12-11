# Report Codex app-server health across the local Windows fleet.
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$targets = @(
    [pscustomobject]@{
        Machine = "wkpc"
        Alias = "wkpc"
        RunnerKind = "service"
        RunnerName = "CodexAppServer-wkpc"
        User = "qiaozhu"
        Address = "10.126.126.2"
        Overlay = "10.126.126.2"
        Access = "wss://10.126.126.2:443"
    }
    [pscustomobject]@{
        Machine = "wkwj"
        Alias = "wkwj"
        RunnerKind = "service"
        RunnerName = "CodexAppServer-wkwj"
        User = "wj"
        Address = "10.126.126.3"
        Overlay = "10.126.126.3"
        Access = "wss://10.126.126.3:443"
    }
    [pscustomobject]@{
        Machine = "ct01"
        Alias = "ct01"
        RunnerKind = "task"
        RunnerName = "CodexAppServer-ct01"
        User = "VT-X750"
        Address = "10.126.126.4"
        Overlay = "10.126.126.4"
        Access = "codex-ct01"
    }
    [pscustomobject]@{
        Machine = "ct02"
        Alias = "ct02"
        RunnerKind = "task"
        RunnerName = "CodexAppServer-ct02"
        User = "VT-X750"
        Address = "10.126.126.5"
        Overlay = "10.126.126.5"
        Access = "codex-ct02"
    }
)

function Get-LocalMachineRole {
    $names = @(
        $env:COMPUTERNAME
        [Environment]::MachineName
    ) | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() }

    if ($names -contains "wkpc") { return "wkpc" }
    if ($names -contains "wkwj" -or $names -contains "desktop-2kdlp0l") { return "wkwj" }
    if ($names -contains "qzp15" -or $names -contains "p15") { return "p15" }
    return $null
}

function Get-CodexVersion {
    $output = & codex --version 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    return $output.Trim()
}

function Get-LocalStatus {
    param([pscustomobject]$Target)

    $runner = if ($Target.RunnerKind -eq "service") {
        (Get-Service -Name $Target.RunnerName -ErrorAction Stop).Status.ToString()
    }
    else {
        (Get-ScheduledTask -TaskName $Target.RunnerName -ErrorAction Stop).State.ToString()
    }
    $ready = & curl.exe -s -o NUL -w "%{http_code}" "http://127.0.0.1:18765/readyz"
    return [pscustomobject]@{
        Machine = $Target.Machine
        Overlay = $Target.Overlay
        State = $runner
        Health = $ready
        Access = $Target.Access
        Codex = Get-CodexVersion
    }
}

function Get-RemoteStatus {
    param([pscustomobject]$Target)

    $remoteScript = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$runnerKind = '$($Target.RunnerKind)'
`$runnerName = '$($Target.RunnerName)'
if (`$runnerKind -eq 'service') {
    `$runner = (Get-Service -Name `$runnerName).Status.ToString()
} else {
    `$runner = (Get-ScheduledTask -TaskName `$runnerName).State.ToString()
}
`$health = & curl.exe -s -o NUL -w '%{http_code}' 'http://127.0.0.1:18765/readyz'
`$codexVersion = (& codex --version 2>&1 | Out-String).Trim()
[ordered]@{
    runner = `$runner
    health = `$health
    codex = `$codexVersion
} | ConvertTo-Json -Compress
"@
    $encoded = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($remoteScript)
    )
    $identity = Join-Path $HOME ".ssh\id_ed25519"
    $destination = "$($Target.User)@$($Target.Address)"
    $logRoot = Join-Path $env:LOCALAPPDATA "CodexRemote\logs"
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    $id = [guid]::NewGuid().ToString("N")
    $stdinPath = Join-Path $logRoot "fleet-$id.stdin"
    $stdoutPath = Join-Path $logRoot "fleet-$id.out"
    $stderrPath = Join-Path $logRoot "fleet-$id.err"
    [IO.File]::WriteAllText($stdinPath, "", (New-Object Text.UTF8Encoding($false)))
    $sshArguments = @(
        "-n"
        "-o", "BatchMode=yes"
        "-o", "ConnectTimeout=8"
        "-o", "StrictHostKeyChecking=accept-new"
        "-o", "HostKeyAlias=$($Target.Machine)"
        "-i", $identity
        "-o", "IdentitiesOnly=yes"
        $destination
        "powershell.exe"
        "-NoProfile"
        "-EncodedCommand"
        $encoded
    )
    try {
        $process = Start-Process `
            -FilePath "ssh.exe" `
            -ArgumentList $sshArguments `
            -WindowStyle Hidden `
            -RedirectStandardInput $stdinPath `
            -RedirectStandardOutput $stdoutPath `
            -RedirectStandardError $stderrPath `
            -Wait `
            -PassThru
        $json = [string](Get-Content -LiteralPath $stdoutPath -Raw -ErrorAction SilentlyContinue)
        $errorText = [string](Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue)
    }
    finally {
        Remove-Item -LiteralPath $stdinPath, $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
    if ($process.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($json)) {
        throw "Unable to query $($Target.Machine): $($errorText.Trim())"
    }
    $status = $json.Trim() | ConvertFrom-Json
    return [pscustomobject]@{
        Machine = $Target.Machine
        Overlay = $Target.Overlay
        State = $status.runner
        Health = $status.health
        Access = $Target.Access
        Codex = $status.codex
    }
}

$localRole = Get-LocalMachineRole
$rows = foreach ($target in $targets) {
    if ($target.Machine -eq $localRole) {
        Get-LocalStatus -Target $target
    }
    else {
        Get-RemoteStatus -Target $target
    }
}

$rows |
    Select-Object `
        @{ Name = "Machine"; Expression = { $_.Machine } },
        @{ Name = "Overlay"; Expression = { $_.Overlay } },
        @{ Name = "State"; Expression = { $_.State } },
        @{ Name = "Health"; Expression = { $_.Health } },
        @{ Name = "Access"; Expression = { $_.Access } },
        @{ Name = "Codex"; Expression = {
            if ($_.Codex -match "codex-cli\s+([^\s]+)") {
                $Matches[1]
            }
            else {
                $_.Codex
            }
        } } |
    Format-Table -AutoSize
