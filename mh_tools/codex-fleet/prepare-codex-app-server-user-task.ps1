# Prepare the local app-server port before a user-level task starts the server.
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$TaskName,

    [Parameter(Mandatory)]
    [string]$LegacyServiceName,

    [ValidateRange(1, 65535)]
    [int]$ListenPort = 18765,

    [ValidateRange(5, 120)]
    [int]$TimeoutSeconds = 30
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$logDirectory = Join-Path $env:LOCALAPPDATA "CodexAppServer\logs"
New-Item -ItemType Directory -Force -Path $logDirectory | Out-Null
$logPath = Join-Path $logDirectory "prepare-user-task.log"

function Write-PrepareLog {
    param([string]$Message)

    $line = "{0} task={1} {2}" -f
        (Get-Date -Format "o"),
        $TaskName,
        $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

try {
    Write-PrepareLog "begin"

    $legacyService = Get-Service -Name $LegacyServiceName -ErrorAction SilentlyContinue
    if ($legacyService) {
        if ($legacyService.Status -ne "Stopped") {
            Write-PrepareLog "stopping legacy service $LegacyServiceName"
            Stop-Service -Name $LegacyServiceName -Force
            $legacyService.WaitForStatus(
                [System.ServiceProcess.ServiceControllerStatus]::Stopped,
                [TimeSpan]::FromSeconds($TimeoutSeconds)
            )
        }
        else {
            Write-PrepareLog "legacy service already stopped"
        }
    }
    else {
        Write-PrepareLog "legacy service not installed"
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $listener = Get-NetTCPConnection `
            -State Listen `
            -LocalPort $ListenPort `
            -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $listener) {
            Write-PrepareLog "port $ListenPort is available"
            return
        }

        $process = Get-CimInstance `
            -ClassName Win32_Process `
            -Filter "ProcessId=$($listener.OwningProcess)" `
            -ErrorAction SilentlyContinue
        $isMatchingAppServer = (
            $process -and
            $process.Name -eq "codex.exe" -and
            $process.CommandLine -like "*app-server*" -and
            $process.CommandLine -like "*--listen*ws://127.0.0.1:$ListenPort*"
        )
        if ($isMatchingAppServer) {
            Write-PrepareLog "stopping orphan app-server process $($process.ProcessId)"
            Stop-Process -Id $process.ProcessId -Force -ErrorAction Stop
        }
        else {
            $details = if ($process) {
                "$($process.Name) pid=$($process.ProcessId)"
            }
            else {
                "pid=$($listener.OwningProcess)"
            }
            throw "Port $ListenPort is held by an unrelated process: $details"
        }

        Start-Sleep -Milliseconds 250
    }

    throw "Port $ListenPort did not become available within $TimeoutSeconds seconds"
}
catch {
    Write-PrepareLog "failed: $($_.Exception.Message)"
    throw
}
