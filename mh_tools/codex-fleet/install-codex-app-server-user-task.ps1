# Install the app-server as an interactive user-logon scheduled task.
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet("Auto", "wkpc", "wkwj")]
    [string]$Machine = "Auto",

    [ValidateNotNullOrEmpty()]
    [string]$WorkingDirectory = "D:\cdxrmt",

    [string]$CodexExe,

    [string]$HiddenHostExe,

    [string]$CscExe,

    [string]$TokenPath = "C:\ProgramData\CodexAppServer\ws-token",

    [ValidateRange(1, 65535)]
    [int]$ListenPort = 18765,

    [switch]$RestartNow
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Get-MachineRole {
    if ($Machine -ne "Auto") {
        return $Machine
    }

    $name = $env:COMPUTERNAME.ToLowerInvariant()
    if ($name -eq "wkpc") {
        return "wkpc"
    }
    if ($name -eq "wkwj" -or $name -eq "desktop-2kdlp0l") {
        return "wkwj"
    }
    throw "Unknown machine '$env:COMPUTERNAME'. Pass -Machine wkpc or -Machine wkwj."
}

function Get-AccountSid {
    param([string]$Identity)

    try {
        return ([System.Security.Principal.SecurityIdentifier]::new($Identity)).Value
    }
    catch {
        return (
            [System.Security.Principal.NTAccount]::new($Identity).Translate(
                [System.Security.Principal.SecurityIdentifier]
            )
        ).Value
    }
}

function Test-AppServerReady {
    $status = & curl.exe `
        -s `
        -o NUL `
        -w "%{http_code}" `
        "http://127.0.0.1:$ListenPort/readyz"
    return $LASTEXITCODE -eq 0 -and [string]$status -eq "200"
}

function Wait-ForAppServerReady {
    param([int]$TimeoutSeconds = 60)

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-AppServerReady) {
            return
        }
        Start-Sleep -Milliseconds 500
    }
    throw "app-server did not become ready within $TimeoutSeconds seconds"
}

$machineRole = Get-MachineRole
$taskName = "CodexAppServer-$machineRole-user"
$legacyServiceName = "CodexAppServer-$machineRole"
$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$currentUserSid = Get-AccountSid -Identity $currentUser
$prepareSource = Join-Path $PSScriptRoot "prepare-codex-app-server-user-task.ps1"
$hiddenHostSource = Join-Path `
    $PSScriptRoot `
    "hidden-process-host\CodexHiddenProcessHost.cs"
$toolDirectory = Join-Path $HOME ".codex\tools"
$prepareScript = Join-Path $toolDirectory "prepare-codex-app-server-user-task.ps1"

if ([string]::IsNullOrWhiteSpace($CodexExe)) {
    $CodexExe = Join-Path $HOME "AppData\Local\Programs\OpenAI\Codex\bin\codex.exe"
}
if ([string]::IsNullOrWhiteSpace($HiddenHostExe)) {
    $HiddenHostExe = Join-Path $toolDirectory "CodexHiddenProcessHost.exe"
}
if ([string]::IsNullOrWhiteSpace($CscExe)) {
    $CscExe = Join-Path `
        $env:WINDIR `
        "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
}

if (-not (Test-Path -LiteralPath $prepareSource)) {
    throw "Missing preparation script: $prepareSource"
}
if (-not (Test-Path -LiteralPath $hiddenHostSource)) {
    throw "Missing hidden process host source: $hiddenHostSource"
}
if (-not (Test-Path -LiteralPath $CscExe)) {
    throw "C# compiler not found: $CscExe"
}
if (-not (Test-Path -LiteralPath $CodexExe)) {
    throw "Codex executable not found: $CodexExe"
}
if (-not (Test-Path -LiteralPath $TokenPath)) {
    throw "WebSocket token file not found: $TokenPath"
}
if (-not (Test-Path -LiteralPath $WorkingDirectory -PathType Container)) {
    throw "App-server working directory not found: $WorkingDirectory"
}

$token = [IO.File]::ReadAllText($TokenPath).Trim()
$tokenIsEmpty = [string]::IsNullOrWhiteSpace($token)
$token = $null
if ($tokenIsEmpty) {
    throw "WebSocket token file is empty: $TokenPath"
}

$codexVersion = (& $CodexExe --version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0) {
    throw "Codex executable failed its version check: $codexVersion"
}

if ($PSCmdlet.ShouldProcess($prepareScript, "Install app-server preparation script")) {
    New-Item -ItemType Directory -Force -Path $toolDirectory | Out-Null
    Copy-Item -LiteralPath $prepareSource -Destination $prepareScript -Force
}
if (
    $PSCmdlet.ShouldProcess($HiddenHostExe, "Compile the hidden app-server process host") -and
    (
        -not (Test-Path -LiteralPath $HiddenHostExe) -or
        (Get-Item -LiteralPath $hiddenHostSource).LastWriteTimeUtc -gt
            (Get-Item -LiteralPath $HiddenHostExe).LastWriteTimeUtc
    )
) {
    & $CscExe `
        /nologo `
        /target:winexe `
        /optimize+ `
        "/out:$HiddenHostExe" `
        $hiddenHostSource
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $HiddenHostExe)) {
        throw "Failed to compile the hidden process host."
    }
}

$prepareArguments = (
    "-NoProfile -NonInteractive -ExecutionPolicy Bypass " +
    "-File `"$prepareScript`" " +
    "-TaskName `"$taskName`" " +
    "-LegacyServiceName `"$legacyServiceName`" " +
    "-ListenPort $ListenPort"
)
$appServerArguments = @(
    "app-server"
    "--listen"
    "ws://127.0.0.1:$ListenPort"
    "--ws-auth"
    "capability-token"
    "--ws-token-file"
    $TokenPath
)
$serverArguments = (
    "--exe `"$CodexExe`" " +
    (($appServerArguments | ForEach-Object { "--arg `"$_`"" }) -join " ")
)

$prepareAction = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument $prepareArguments
$serverAction = New-ScheduledTaskAction `
    -Execute $HiddenHostExe `
    -Argument $serverArguments `
    -WorkingDirectory $WorkingDirectory
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
$principal = New-ScheduledTaskPrincipal `
    -UserId $currentUser `
    -LogonType Interactive `
    -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 10 `
    -RestartInterval (New-TimeSpan -Minutes 1)
$description = (
    "Run Codex app-server in the interactive $currentUser session. " +
    "The hidden process host suppresses the console window and owns the child lifetime. " +
    "The preparation action stops the legacy $legacyServiceName service " +
    "before the user-owned app-server binds port $ListenPort."
)

if ($PSCmdlet.ShouldProcess($taskName, "Register app-server user logon task")) {
    Register-ScheduledTask `
        -TaskName $taskName `
        -Action $prepareAction, $serverAction `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description $description `
        -Force | Out-Null
}

if ($WhatIfPreference) {
    [ordered]@{
        machine = $machineRole
        task = $taskName
        user = $currentUser
        workingDirectory = $WorkingDirectory
        codex = $CodexExe
        hiddenHost = $HiddenHostExe
        codexVersion = $codexVersion
        port = $ListenPort
        action = "would register the user logon task"
        legacyService = $legacyServiceName
    } | ConvertTo-Json -Compress
    return
}

$task = Get-ScheduledTask -TaskName $taskName
if ($task.Actions.Count -ne 2) {
    throw "Expected two task actions for $taskName, got $($task.Actions.Count)"
}
$taskUserSid = Get-AccountSid -Identity ([string]$task.Principal.UserId)
if ($taskUserSid -ne $currentUserSid) {
    throw "Task principal mismatch: $($task.Principal.UserId) != $currentUser"
}
if (
    [string]$task.Actions[1].Execute -ne $HiddenHostExe -or
    [string]$task.Actions[1].WorkingDirectory -ne $WorkingDirectory
) {
    throw "Task hidden-host action was not registered with the expected executable and directory"
}

$legacyService = Get-Service -Name $legacyServiceName -ErrorAction SilentlyContinue
$legacyServiceStartType = if ($legacyService) {
    $legacyService.StartType.ToString()
}
else {
    $null
}
if ($legacyService -and $legacyService.StartType -eq "Automatic") {
    Write-Warning (
        "Legacy service $legacyServiceName is still registered for automatic startup. " +
        "Keep it only if it is the intended primary runner. If this migration is required, " +
        "confirm the user task is healthy and run " +
        "remove-codex-app-server-legacy-service.ps1 from an elevated PowerShell."
    )
}

if ($RestartNow) {
    if ($PSCmdlet.ShouldProcess($taskName, "Switch app-server to the user logon task")) {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        & $prepareScript `
            -TaskName $taskName `
            -LegacyServiceName $legacyServiceName `
            -ListenPort $ListenPort

        Start-ScheduledTask -TaskName $taskName
        try {
            Wait-ForAppServerReady
        }
        catch {
            Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            $legacyService = Get-Service `
                -Name $legacyServiceName `
                -ErrorAction SilentlyContinue
            if ($legacyService -and $legacyService.StartType -ne "Disabled") {
                Start-Service -Name $legacyServiceName -ErrorAction SilentlyContinue
            }
            throw
        }
    }
}

$listener = Get-NetTCPConnection `
    -State Listen `
    -LocalPort $ListenPort `
    -ErrorAction SilentlyContinue |
    Select-Object -First 1
$serverProcess = if ($listener) {
    Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
}

[ordered]@{
    machine = $machineRole
    task = $taskName
    taskState = (Get-ScheduledTask -TaskName $taskName).State.ToString()
    user = $currentUser
    workingDirectory = $WorkingDirectory
    codex = $CodexExe
    hiddenHost = $HiddenHostExe
    codexVersion = $codexVersion
    port = $ListenPort
    ready = Test-AppServerReady
    serverPid = $serverProcess.Id
    serverSession = $serverProcess.SessionId
    legacyService = $legacyServiceName
    legacyServiceStartType = $legacyServiceStartType
    legacyServiceRemovalRequired = (
        $legacyService -and $legacyService.StartType -eq "Automatic"
    )
} | ConvertTo-Json -Compress
