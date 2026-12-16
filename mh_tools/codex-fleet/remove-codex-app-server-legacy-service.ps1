# Remove the obsolete LocalSystem app-server service after user-task cutover.
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet("Auto", "wkpc", "wkwj")]
    [string]$Machine = "Auto",

    [ValidateRange(1, 65535)]
    [int]$ListenPort = 18765,

    [string]$BackupDirectory = "C:\ProgramData\CodexAppServer\install",

    [string]$NssmExe = "D:\apps\nssm\nssm.exe"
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

function Get-AppServerListener {
    $connection = Get-NetTCPConnection `
        -State Listen `
        -LocalPort $ListenPort `
        -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $connection) {
        return $null
    }

    $process = Get-CimInstance `
        -ClassName Win32_Process `
        -Filter "ProcessId=$($connection.OwningProcess)" `
        -ErrorAction SilentlyContinue
    if (-not $process) {
        return $null
    }
    $owner = Invoke-CimMethod `
        -InputObject $process `
        -MethodName GetOwner `
        -ErrorAction SilentlyContinue
    if (-not $owner -or $owner.ReturnValue -ne 0) {
        return $null
    }
    $parent = Get-CimInstance `
        -ClassName Win32_Process `
        -Filter "ProcessId=$($process.ParentProcessId)" `
        -ErrorAction SilentlyContinue

    [pscustomobject]@{
        ProcessId = [int]$process.ProcessId
        Name = [string]$process.Name
        Owner = "$($owner.Domain)\$($owner.User)"
        ParentProcessId = [int]$process.ParentProcessId
        ParentExecutablePath = if ($parent) {
            [string]$parent.ExecutablePath
        }
        else {
            $null
        }
    }
}

function Assert-UserTaskOwnsAppServer {
    param([pscustomobject]$Task)

    if (@($Task.Actions).Count -eq 0) {
        throw "User task $taskName has no actions."
    }
    $listener = Get-AppServerListener
    if (-not $listener) {
        throw "No process is listening on port $ListenPort."
    }
    if ($listener.Name -ine "codex.exe") {
        throw (
            "Port $ListenPort is owned by $($listener.Name), " +
            "not the expected codex.exe process."
        )
    }

    $taskSid = Get-AccountSid -Identity ([string]$Task.Principal.UserId)
    $listenerSid = Get-AccountSid -Identity $listener.Owner
    if ($taskSid -ne $listenerSid) {
        throw (
            "User task $taskName runs as $($Task.Principal.UserId), but " +
            "the listener is owned by $($listener.Owner)."
        )
    }

    $hiddenHostAction = @($Task.Actions)[-1]
    $hiddenHostExe = [string]$hiddenHostAction.Execute
    if ([string]::IsNullOrWhiteSpace($hiddenHostExe)) {
        throw "User task $taskName has no hidden-host executable."
    }
    if ($listener.ParentExecutablePath -ine $hiddenHostExe) {
        throw (
            "The listener process was not started by the user task's hidden host. " +
            "Expected parent '$hiddenHostExe', got '$($listener.ParentExecutablePath)'."
        )
    }
    return $listener
}

function Test-AppServerReady {
    $status = & curl.exe `
        -s `
        -o NUL `
        -w "%{http_code}" `
        "http://127.0.0.1:$ListenPort/readyz"
    return $LASTEXITCODE -eq 0 -and [string]$status -eq "200"
}

function Get-NssmValue {
    param(
        [string]$ServiceName,
        [string]$Key
    )

    $value = & $NssmExe get $ServiceName $Key 2>$null
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    return ($value | Out-String).Trim()
}

$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
$isAdministrator = $principal.IsInRole(
    [System.Security.Principal.WindowsBuiltInRole]::Administrator
)
$machineRole = Get-MachineRole
$taskName = "CodexAppServer-$machineRole-user"
$serviceName = "CodexAppServer-$machineRole"
$serviceRegistryPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName"

$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if (-not $task -or $task.State.ToString() -ne "Running") {
    throw "User task $taskName must be Running before the legacy service is removed."
}
$listener = Assert-UserTaskOwnsAppServer -Task $task
if (-not (Test-AppServerReady)) {
    throw "app-server must return 200 from /readyz before the legacy service is removed."
}

$service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
if (-not $service -and -not (Test-Path -LiteralPath $serviceRegistryPath)) {
    [ordered]@{
        machine = $machineRole
        service = $serviceName
        removed = $false
        alreadyAbsent = $true
        task = $taskName
        taskState = $task.State.ToString()
        ready = $true
        listenerPid = $listener.ProcessId
        listenerOwner = $listener.Owner
    } | ConvertTo-Json -Compress
    return
}

$serviceInfo = Get-CimInstance `
    -ClassName Win32_Service `
    -Filter "Name='$serviceName'" `
    -ErrorAction SilentlyContinue
if (-not $serviceInfo) {
    throw "Service $serviceName has a registry key but is not registered with the Service Control Manager."
}
if ([string]$serviceInfo.PathName -ne $NssmExe) {
    throw (
        "Refusing to remove $serviceName because its service host is " +
        "'$($serviceInfo.PathName)', not '$NssmExe'."
    )
}
if (-not $isAdministrator -and -not $WhatIfPreference) {
    throw "Removing $serviceName requires an elevated PowerShell session."
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$registryBackup = Join-Path $BackupDirectory "$serviceName-$stamp.reg"
$configurationBackup = Join-Path $BackupDirectory "$serviceName-$stamp.json"

if ($PSCmdlet.ShouldProcess($serviceName, "Stop and remove legacy app-server service")) {
    if (-not (Test-Path -LiteralPath $NssmExe)) {
        throw "NSSM executable not found: $NssmExe"
    }
    New-Item -ItemType Directory -Force -Path $BackupDirectory | Out-Null

    & reg.exe export `
        "HKLM\SYSTEM\CurrentControlSet\Services\$serviceName" `
        $registryBackup `
        /y | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to export the legacy service registry key."
    }

    $nssmKeys = @(
        "Application"
        "AppParameters"
        "AppDirectory"
        "AppStdout"
        "AppStderr"
        "AppRotateFiles"
        "AppRotateOnline"
        "AppRotateBytes"
        "Start"
        "ObjectName"
        "DisplayName"
        "Description"
    )
    $configuration = [ordered]@{
        service = $serviceName
        capturedAt = (Get-Date -Format "o")
        serviceStartName = $serviceInfo.StartName
        serviceStartMode = $serviceInfo.StartMode
        values = [ordered]@{}
    }
    foreach ($key in $nssmKeys) {
        $configuration.values[$key] = Get-NssmValue `
            -ServiceName $serviceName `
            -Key $key
    }
    [IO.File]::WriteAllText(
        $configurationBackup,
        ($configuration | ConvertTo-Json -Depth 5),
        [Text.UTF8Encoding]::new($false)
    )

    if ($service.Status -ne "Stopped") {
        Stop-Service -Name $serviceName -Force
        $service.WaitForStatus(
            [System.ServiceProcess.ServiceControllerStatus]::Stopped,
            [TimeSpan]::FromSeconds(30)
        )
    }

    & $NssmExe remove $serviceName confirm
    if ($LASTEXITCODE -ne 0) {
        throw "NSSM failed to remove $serviceName."
    }

    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (
        (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) -and
        [DateTime]::UtcNow -lt $deadline
    ) {
        Start-Sleep -Milliseconds 250
    }
    if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) {
        throw "Service $serviceName is still registered after removal."
    }
    $task = Get-ScheduledTask -TaskName $taskName
    if ($task.State.ToString() -ne "Running") {
        throw (
            "The legacy service was removed, but user task $taskName is no longer running. " +
            "Use $configurationBackup and $registryBackup for rollback review."
        )
    }
    try {
        $listener = Assert-UserTaskOwnsAppServer -Task $task
        if (-not (Test-AppServerReady)) {
            throw "The app-server did not return 200 from /readyz."
        }
    }
    catch {
        throw (
            "The legacy service was removed, but the user task is not healthy: " +
            "$($_.Exception.Message) Use $configurationBackup and $registryBackup for rollback review."
        )
    }
}

[ordered]@{
    machine = $machineRole
    service = $serviceName
    removed = -not [bool](Get-Service -Name $serviceName -ErrorAction SilentlyContinue)
    alreadyAbsent = $false
    task = $taskName
    taskState = (Get-ScheduledTask -TaskName $taskName).State.ToString()
    ready = Test-AppServerReady
    listenerPid = $listener.ProcessId
    listenerOwner = $listener.Owner
    registryBackup = $registryBackup
    configurationBackup = $configurationBackup
} | ConvertTo-Json -Compress
