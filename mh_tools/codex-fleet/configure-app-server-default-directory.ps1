# Set one default working directory for every Codex app-server runner.
[CmdletBinding()]
param(
    [string[]]$Targets = @("All"),

    [ValidateNotNullOrEmpty()]
    [string]$DefaultDirectory = "D:\cdxrmt"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$sshExe = (Get-Command ssh.exe -ErrorAction Stop).Source
$identity = Join-Path $HOME ".ssh\id_ed25519"

$targetDefinitions = @{
    wkpc = @{
        Alias = "wkpc"
        User = "qiaozhu"
        Kind = "service"
        Runner = "CodexAppServer-wkpc"
    }
    wkwj = @{
        Alias = "wkwj"
        User = "wj"
        Kind = "service"
        Runner = "CodexAppServer-wkwj"
    }
    ct01 = @{
        Alias = "ct01"
        User = "VT-X750"
        Kind = "task"
        Runner = "CodexAppServer-ct01"
    }
    ct02 = @{
        Alias = "ct02"
        User = "VT-X750"
        Kind = "task"
        Runner = "CodexAppServer-ct02"
    }
}

function Get-SshArguments {
    param([hashtable]$Target)

    return @(
        "-n"
        "-o", "BatchMode=yes"
        "-o", "ConnectTimeout=8"
        "-o", "StrictHostKeyChecking=accept-new"
        "-o", "HostKeyAlias=$($Target.Alias)"
        "-i", $identity
        "-o", "IdentitiesOnly=yes"
        "$($Target.User)@$($Target.Alias)"
        "powershell.exe"
        "-NoProfile"
        "-EncodedCommand"
    )
}

function Get-FreeLoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return ([Net.IPEndPoint]$listener.LocalEndpoint).Port
    }
    finally {
        $listener.Stop()
    }
}

function Test-TcpPort {
    param(
        [string]$Address,
        [int]$Port,
        [int]$TimeoutMilliseconds = 3000
    )

    $client = [Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($Address, $Port)
        return $task.Wait($TimeoutMilliseconds) -and $client.Connected
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

function Start-AppServerTunnel {
    param([hashtable]$Target)

    $localPort = Get-FreeLoopbackPort
    $arguments = @(
        "-N"
        "-o", "BatchMode=yes"
        "-o", "ConnectTimeout=8"
        "-o", "ExitOnForwardFailure=yes"
        "-o", "StrictHostKeyChecking=accept-new"
        "-o", "HostKeyAlias=$($Target.Alias)"
        "-i", $identity
        "-o", "IdentitiesOnly=yes"
        "-L", "127.0.0.1:${localPort}:127.0.0.1:18765"
        "$($Target.User)@$($Target.Alias)"
    )
    $logRoot = Join-Path $env:LOCALAPPDATA "CodexRemote\logs"
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    $id = [guid]::NewGuid().ToString("N")
    $stdoutPath = Join-Path $logRoot "admin-$id.out.log"
    $stderrPath = Join-Path $logRoot "admin-$id.err.log"
    $process = Start-Process `
        -FilePath $sshExe `
        -ArgumentList $arguments `
        -WindowStyle Hidden `
        -RedirectStandardOutput $stdoutPath `
        -RedirectStandardError $stderrPath `
        -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($process.HasExited) {
            $errorText = Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue
            throw "SSH tunnel to $($Target.Alias) failed: $errorText"
        }
        if (Test-TcpPort -Address "127.0.0.1" -Port $localPort -TimeoutMilliseconds 300) {
            return [pscustomobject]@{
                Process = $process
                LocalPort = $localPort
            }
        }
        Start-Sleep -Milliseconds 200
    }
    Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
    throw "SSH tunnel to $($Target.Alias) did not become ready"
}

function Get-RemoteToken {
    param([hashtable]$Target)

    $arguments = (Get-SshArguments -Target $Target)[0..13] + @(
        "cmd.exe"
        "/c"
        "type C:\ProgramData\CodexAppServer\ws-token"
    )
    $token = (& $sshExe @arguments 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "Unable to read app-server token from $($Target.Alias)"
    }
    return $token
}

function Send-WebSocketText {
    param(
        [Net.WebSockets.ClientWebSocket]$Socket,
        [string]$Text
    )

    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $segment = [ArraySegment[byte]]::new($bytes)
    $null = $Socket.SendAsync(
        $segment,
        [Net.WebSockets.WebSocketMessageType]::Text,
        $true,
        [Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()
}

function Receive-WebSocketText {
    param([Net.WebSockets.ClientWebSocket]$Socket)

    $stream = [IO.MemoryStream]::new()
    try {
        do {
            $buffer = New-Object byte[] 65536
            $segment = [ArraySegment[byte]]::new($buffer)
            $result = $Socket.ReceiveAsync(
                $segment,
                [Threading.CancellationToken]::None
            ).GetAwaiter().GetResult()
            if ($result.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) {
                throw "app-server WebSocket closed"
            }
            $stream.Write($buffer, 0, $result.Count)
        } while (-not $result.EndOfMessage)
        return [Text.Encoding]::UTF8.GetString($stream.ToArray())
    }
    finally {
        $stream.Dispose()
    }
}

function Receive-RpcResponse {
    param(
        [Net.WebSockets.ClientWebSocket]$Socket,
        [int]$RequestId
    )

    while ($true) {
        $message = Receive-WebSocketText -Socket $Socket | ConvertFrom-Json
        if ($message.id -ne $RequestId) {
            continue
        }
        if ($message.error) {
            throw "app-server RPC $RequestId failed: $($message.error | ConvertTo-Json -Compress)"
        }
        return $message
    }
}

function Invoke-AppServerCommand {
    param(
        [string]$Machine,
        [hashtable]$Target,
        [string]$Script
    )

    $tunnel = $null
    $socket = $null
    try {
        if ($Machine -eq "wkpc") {
            $endpoint = "ws://127.0.0.1:18765"
            $token = [IO.File]::ReadAllText(
                "C:\ProgramData\CodexAppServer\ws-token"
            ).Trim()
        }
        else {
            $tunnel = Start-AppServerTunnel -Target $Target
            $endpoint = "ws://127.0.0.1:$($tunnel.LocalPort)"
            $token = Get-RemoteToken -Target $Target
        }

        $socket = [Net.WebSockets.ClientWebSocket]::new()
        $socket.Options.SetRequestHeader("Authorization", "Bearer $token")
        $null = $socket.ConnectAsync(
            [Uri]$endpoint,
            [Threading.CancellationToken]::None
        ).GetAwaiter().GetResult()

        $initialize = @{
            id = 1
            method = "initialize"
            params = @{
                clientInfo = @{
                    name = "codex-fleet-admin"
                    version = "1.0"
                }
                capabilities = @{
                    experimentalApi = $true
                }
            }
        } | ConvertTo-Json -Compress -Depth 8
        Send-WebSocketText -Socket $socket -Text $initialize
        $null = Receive-RpcResponse -Socket $socket -RequestId 1
        Send-WebSocketText `
            -Socket $socket `
            -Text (@{ method = "initialized" } | ConvertTo-Json -Compress)

        $encoded = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($Script)
        )
        $request = @{
            id = 2
            method = "command/exec"
            params = @{
                command = @(
                    "powershell.exe"
                    "-NoProfile"
                    "-NonInteractive"
                    "-EncodedCommand"
                    $encoded
                )
                sandboxPolicy = @{ type = "dangerFullAccess" }
                outputBytesCap = 1048576
                timeoutMs = 60000
            }
        } | ConvertTo-Json -Compress -Depth 10
        Send-WebSocketText -Socket $socket -Text $request
        $response = Receive-RpcResponse -Socket $socket -RequestId 2
        if ($response.result.exitCode -ne 0) {
            throw (
                "$Machine privileged configuration failed with exit code " +
                "$($response.result.exitCode): $($response.result.stderr)"
            )
        }
        $stdout = [string]$response.result.stdout
        $marker = "@@CODEX_FLEET_RESULT@@"
        $markerIndex = $stdout.LastIndexOf($marker, [StringComparison]::Ordinal)
        if ($markerIndex -lt 0) {
            throw "$Machine configuration did not return a result marker: $stdout"
        }
        return $stdout.Substring($markerIndex + $marker.Length).Trim()
    }
    finally {
        if ($socket) {
            $socket.Dispose()
        }
        if ($tunnel -and $tunnel.Process -and -not $tunnel.Process.HasExited) {
            Stop-Process -Id $tunnel.Process.Id -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-RemoteConfigurationScript {
    param(
        [hashtable]$Target,
        [string]$Directory
    )

    $restartHelper = @'
param(
    [string]$Kind,
    [string]$Runner,
    [string]$LogPath
)
$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $LogPath) | Out-Null
Start-Sleep -Seconds 3
"$(Get-Date -Format o) restarting $Kind $Runner" | Add-Content -LiteralPath $LogPath
if ($Kind -eq "service") {
    Restart-Service -Name $Runner -Force
}
else {
    Stop-ScheduledTask -TaskName $Runner -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Get-CimInstance Win32_Process -Filter "Name='codex.exe'" |
        Where-Object { $_.CommandLine -like '*app-server --listen ws://127.0.0.1:18765*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-ScheduledTask -TaskName $Runner
}
Start-Sleep -Seconds 2
Unregister-ScheduledTask `
    -TaskName "CodexAppServerDefaultDirectoryRestart" `
    -Confirm:$false `
    -ErrorAction SilentlyContinue
'@

    $registerRestart = @"
`$isUserTask = '$($Target.Kind)' -eq 'user-task'
if (`$isUserTask) {
    `$helperRoot = Join-Path `$env:LOCALAPPDATA 'CodexAppServer'
    `$helperPath = Join-Path `$helperRoot 'restart-for-default-directory.ps1'
    `$logPath = Join-Path `$helperRoot 'logs\default-directory-restart.log'
}
else {
    `$helperRoot = 'C:\ProgramData\CodexAppServer'
    `$helperPath = Join-Path `$helperRoot 'restart-for-default-directory.ps1'
    `$logPath = Join-Path `$helperRoot 'logs\default-directory-restart.log'
}
New-Item -ItemType Directory -Force -Path (Split-Path -Parent `$helperPath), (Split-Path -Parent `$logPath) | Out-Null
[IO.File]::WriteAllText(
    `$helperPath,
    `$restartHelper,
    (New-Object Text.UTF8Encoding(`$false))
)
`$restartArguments = "-NoProfile -ExecutionPolicy Bypass -File `$helperPath -Kind $($Target.Kind) -Runner $($Target.Runner) -LogPath `$logPath"
`$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument `$restartArguments
if (`$isUserTask) {
    `$currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    `$principal = New-ScheduledTaskPrincipal -UserId `$currentUser -LogonType Interactive -RunLevel Limited
}
else {
    `$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
}
`$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
Register-ScheduledTask -TaskName 'CodexAppServerDefaultDirectoryRestart' -Action `$action -Principal `$principal -Settings `$settings -Force | Out-Null
Start-ScheduledTask -TaskName 'CodexAppServerDefaultDirectoryRestart'
"@

    if ($Target.Kind -eq "user-task") {
        return @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$WarningPreference = 'SilentlyContinue'
`$InformationPreference = 'SilentlyContinue'
`$directory = '$Directory'
`$name = '$($Target.Runner)'
`$restartHelper = @'
$restartHelper
'@
New-Item -ItemType Directory -Force -Path `$directory | Out-Null
`$task = Get-ScheduledTask -TaskName `$name
`$serverAction = @(`$task.Actions)[-1]
if (`$serverAction.Execute -like '*powershell.exe') {
    throw "Task `$name does not end with the direct app-server action"
}
`$serverAction.WorkingDirectory = `$directory
Set-ScheduledTask -TaskName `$name -Action `$task.Actions | Out-Null
$registerRestart
'@@CODEX_FLEET_RESULT@@' + ([ordered]@{
    host = `$env:COMPUTERNAME
    runner = `$name
    kind = 'user-task'
    directory = `$directory
    restartScheduled = `$true
} | ConvertTo-Json -Compress)
"@
    }

    if ($Target.Kind -eq "service") {
        return @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$WarningPreference = 'SilentlyContinue'
`$InformationPreference = 'SilentlyContinue'
`$directory = '$Directory'
`$name = '$($Target.Runner)'
`$nssm = 'D:\apps\nssm\nssm.exe'
`$restartHelper = @'
$restartHelper
'@
New-Item -ItemType Directory -Force -Path `$directory | Out-Null
if (-not (Test-Path -LiteralPath `$nssm)) { throw "NSSM not found: `$nssm" }
& `$nssm set `$name AppDirectory `$directory | Out-Null
if (`$LASTEXITCODE -ne 0) { throw "NSSM failed to set AppDirectory for `$name" }
$registerRestart
'@@CODEX_FLEET_RESULT@@' + ([ordered]@{
    host = `$env:COMPUTERNAME
    runner = `$name
    kind = 'service'
    directory = (& `$nssm get `$name AppDirectory)
    restartScheduled = `$true
} | ConvertTo-Json -Compress)
"@
    }

    if ($Target.Kind -ne "task") {
        throw "Unsupported app-server runner kind: $($Target.Kind)"
    }

    return @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$WarningPreference = 'SilentlyContinue'
`$InformationPreference = 'SilentlyContinue'
`$directory = '$Directory'
`$name = '$($Target.Runner)'
`$runnerPath = 'C:\ProgramData\CodexAppServer\run-app-server.ps1'
`$restartHelper = @'
$restartHelper
'@
New-Item -ItemType Directory -Force -Path `$directory | Out-Null
if (-not (Test-Path -LiteralPath `$runnerPath)) { throw "Runner not found: `$runnerPath" }
`$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
Copy-Item -LiteralPath `$runnerPath -Destination "`$runnerPath.before-default-directory-`$stamp" -Force
`$runner = @'
`$ErrorActionPreference = "Stop"
`$env:CODEX_HOME = "C:\Users\VT-X750\.codex"
`$env:USERPROFILE = "C:\Users\VT-X750"
`$env:HOME = "C:\Users\VT-X750"
`$env:APPDATA = "C:\Users\VT-X750\AppData\Roaming"
`$env:LOCALAPPDATA = "C:\Users\VT-X750\AppData\Local"
`$env:TEMP = "C:\Users\VT-X750\AppData\Local\Temp"
`$env:TMP = `$env:TEMP
`$env:PYTHONUTF8 = "1"
`$env:PYTHONIOENCODING = "utf-8"
`$workDirectory = "__DEFAULT_DIRECTORY__"
`$codex = "C:\Users\VT-X750\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe"
`$root = "C:\ProgramData\CodexAppServer"
`$logDir = Join-Path `$root "logs"
`$stdout = Join-Path `$logDir "stdout.log"
`$stderr = Join-Path `$logDir "stderr.log"
New-Item -ItemType Directory -Force -Path `$workDirectory, `$logDir | Out-Null
`$arguments = @("app-server", "--listen", "ws://127.0.0.1:18765", "--ws-auth", "capability-token", "--ws-token-file", (Join-Path `$root "ws-token"))
while (`$true) {
    if ((Test-Path `$stdout) -and ((Get-Item `$stdout).Length -gt 10MB)) {
        Move-Item -LiteralPath `$stdout -Destination (Join-Path `$logDir ("stdout-" + [DateTime]::Now.ToString("yyyyMMdd-HHmmss") + ".log")) -Force
    }
    if ((Test-Path `$stderr) -and ((Get-Item `$stderr).Length -gt 10MB)) {
        Move-Item -LiteralPath `$stderr -Destination (Join-Path `$logDir ("stderr-" + [DateTime]::Now.ToString("yyyyMMdd-HHmmss") + ".log")) -Force
    }
    `$process = Start-Process -FilePath `$codex -ArgumentList `$arguments -WorkingDirectory `$workDirectory -RedirectStandardOutput `$stdout -RedirectStandardError `$stderr -NoNewWindow -PassThru
    `$process.WaitForExit()
    Start-Sleep -Seconds 5
}
'@
`$runner = `$runner.Replace('__DEFAULT_DIRECTORY__', `$directory)
[IO.File]::WriteAllText(`$runnerPath, `$runner, (New-Object Text.UTF8Encoding(`$false)))
`$task = Get-ScheduledTask -TaskName `$name
`$task.Actions[0].WorkingDirectory = `$directory
Set-ScheduledTask -TaskName `$name -Action `$task.Actions | Out-Null
$registerRestart
'@@CODEX_FLEET_RESULT@@' + ([ordered]@{
    host = `$env:COMPUTERNAME
    runner = `$name
    kind = 'task'
    directory = `$directory
    restartScheduled = `$true
    runnerBackup = "`$runnerPath.before-default-directory-`$stamp"
} | ConvertTo-Json -Compress)
"@
}

function Wait-AppServerConfiguration {
    param(
        [string]$Machine,
        [hashtable]$Target,
        [string]$Directory,
        [int]$TimeoutSeconds = 60
    )

    $probe = @"
`$ErrorActionPreference = 'SilentlyContinue'
`$ProgressPreference = 'SilentlyContinue'
`$name = '$($Target.Runner)'
`$directory = '$Directory'
`$runnerHasDirectory = `$false
if ('$($Target.Kind)' -eq 'service') {
    `$status = (Get-Service -Name `$name).Status.ToString()
    `$configured = (& 'D:\apps\nssm\nssm.exe' get `$name AppDirectory).Trim()
}
elseif ('$($Target.Kind)' -eq 'user-task') {
    `$task = Get-ScheduledTask -TaskName `$name
    `$status = `$task.State.ToString()
    `$configured = [string](@(`$task.Actions)[-1].WorkingDirectory)
}
else {
    `$status = (Get-ScheduledTask -TaskName `$name).State.ToString()
    `$configured = [string](Get-ScheduledTask -TaskName `$name).Actions[0].WorkingDirectory
    `$runnerPath = 'C:\ProgramData\CodexAppServer\run-app-server.ps1'
    `$runnerHasDirectory = if (Test-Path -LiteralPath `$runnerPath) {
        (Get-Content -LiteralPath `$runnerPath -Raw -Encoding UTF8).Contains(`$directory)
    } else { `$false }
}
`$health = (& curl.exe -s -o NUL -w '%{http_code}' 'http://127.0.0.1:18765/readyz')
[ordered]@{
    status = `$status
    configured = `$configured
    runnerHasDirectory = `$runnerHasDirectory
    readyz = `$health
} | ConvertTo-Json -Compress
"@
    $encoded = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($probe)
    )
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $last = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($Machine -eq "wkpc") {
            $output = & powershell.exe -NoProfile -EncodedCommand $encoded 2>$null
        }
        else {
            $arguments = (Get-SshArguments -Target $Target) + $encoded
            $output = & $sshExe @arguments 2>$null
        }
        $last = ($output | Out-String).Trim()
        if ($last) {
            try {
                $state = $last | ConvertFrom-Json
                $directoryMatches = (
                    [string]$state.configured -eq $Directory -or
                    $state.runnerHasDirectory -eq $true
                )
                if (
                    $state.status -eq "Running" -and
                    $directoryMatches -and
                    [string]$state.readyz -eq "200"
                ) {
                    return $state
                }
            }
            catch {
            }
        }
        Start-Sleep -Seconds 2
    }
    throw (
        "$Machine did not apply the default directory and become healthy " +
        "within $TimeoutSeconds seconds. Last state: $last"
    )
}

$targetNames = @($Targets | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
if ($targetNames -contains "all") {
    $targetNames = @("wkpc", "wkwj", "ct01", "ct02")
}
$unknownTargets = @($targetNames | Where-Object { -not $targetDefinitions.ContainsKey($_) })
if ($unknownTargets.Count -gt 0) {
    throw "Unknown targets: $($unknownTargets -join ', ')"
}

foreach ($targetName in $targetNames) {
    $target = $targetDefinitions[$targetName]
    $script = Get-RemoteConfigurationScript -Target $target -Directory $DefaultDirectory
    $json = Invoke-AppServerCommand `
        -Machine $targetName `
        -Target $target `
        -Script $script
    $result = $json | ConvertFrom-Json
    $state = Wait-AppServerConfiguration `
        -Machine $targetName `
        -Target $target `
        -Directory $DefaultDirectory
    Write-Output (
        "{0}: {1} directory={2} readyz={3}" -f
            $targetName,
            $state.status,
            $DefaultDirectory,
            $state.readyz
    )
}
