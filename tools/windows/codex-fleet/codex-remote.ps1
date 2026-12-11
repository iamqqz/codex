# Route-aware Codex app-server launcher for the local Windows fleet.
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Target,

    [switch]$List,

    [Alias("h")]
    [switch]$Help,

    [switch]$Doctor,

    [Alias("Route")]
    [ValidateSet("auto", "et", "physical", "local")]
    [string]$RouteMode = "auto",

    [switch]$Quiet,

    [switch]$Optimize,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$CodexArguments
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$script:SshExe = (Get-Command ssh.exe -ErrorAction Stop).Source
$script:DefaultIdentity = Join-Path $HOME ".ssh\id_ed25519"
$script:RemoteTokenPath = "C:\ProgramData\CodexAppServer\ws-token"
$script:LocalTokenPath = "C:\ProgramData\CodexAppServer\ws-token"

$script:Targets = @{
    wkpc = @{
        User = "qiaozhu"
        OverlayAddress = "10.126.126.2"
        DirectWss = "wss://10.126.126.2:443"
        DirectHealth = "https://10.126.126.2/codex-app-server/readyz"
        Candidates = @(
            @{ Name = "overlay"; Address = "10.126.126.2"; Kind = "overlay" }
            @{ Name = "172"; Address = "172.16.0.106"; Kind = "physical" }
        )
    }
    wkwj = @{
        User = "wj"
        OverlayAddress = "10.126.126.3"
        DirectWss = "wss://10.126.126.3:443"
        DirectHealth = "https://10.126.126.3/codex-app-server/readyz"
        Candidates = @(
            @{ Name = "overlay"; Address = "10.126.126.3"; Kind = "overlay" }
            @{ Name = "172"; Address = "172.16.0.125"; Kind = "physical" }
        )
    }
    ct01 = @{
        User = "VT-X750"
        OverlayAddress = "10.126.126.4"
        DirectWss = $null
        DirectHealth = $null
        Candidates = @(
            @{ Name = "overlay"; Address = "10.126.126.4"; Kind = "overlay" }
            @{ Name = "172"; Address = "172.16.0.190"; Kind = "physical" }
            @{ Name = "47"; Address = "192.168.47.204"; Kind = "physical" }
        )
    }
    ct02 = @{
        User = "VT-X750"
        OverlayAddress = "10.126.126.5"
        DirectWss = $null
        DirectHealth = $null
        Candidates = @(
            @{ Name = "overlay"; Address = "10.126.126.5"; Kind = "overlay" }
            @{ Name = "172"; Address = "172.16.0.154"; Kind = "physical" }
            @{ Name = "10"; Address = "192.168.10.225"; Kind = "physical" }
        )
    }
}

function Write-Status {
    param([string]$Message)
    if (-not $Quiet) {
        Write-Host $Message
    }
}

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

function Get-IdentityPath {
    param([string]$UserName)

    if ($UserName -eq $env:USERNAME -and (Test-Path -LiteralPath $script:DefaultIdentity)) {
        return $script:DefaultIdentity
    }
    if (Test-Path -LiteralPath $script:DefaultIdentity) {
        return $script:DefaultIdentity
    }
    return $null
}

function Get-SshOptions {
    param(
        [string]$TargetName,
        [string]$UserName
    )

    $options = @(
        "-n"
        "-o", "BatchMode=yes"
        "-o", "ConnectTimeout=4"
        "-o", "StrictHostKeyChecking=accept-new"
        "-o", "ServerAliveInterval=20"
        "-o", "ServerAliveCountMax=3"
        "-o", "HostKeyAlias=$TargetName"
    )
    $identity = Get-IdentityPath -UserName $UserName
    if ($identity) {
        $options += @("-i", $identity, "-o", "IdentitiesOnly=yes")
    }
    return $options
}

function Test-TcpPort {
    param(
        [string]$Address,
        [int]$Port,
        [int]$TimeoutMilliseconds = 1500
    )

    $client = New-Object Net.Sockets.TcpClient
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $task = $client.ConnectAsync($Address, $Port)
        if (-not $task.Wait($TimeoutMilliseconds) -or -not $client.Connected) {
            return [pscustomobject]@{
                Success = $false
                Milliseconds = $null
                Error = "timeout"
            }
        }
        $watch.Stop()
        return [pscustomobject]@{
            Success = $true
            Milliseconds = [math]::Round($watch.Elapsed.TotalMilliseconds, 1)
            Error = $null
        }
    }
    catch {
        return [pscustomobject]@{
            Success = $false
            Milliseconds = $null
            Error = $_.Exception.Message
        }
    }
    finally {
        $client.Dispose()
    }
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

function Get-EasyTierCliPath {
    $command = Get-Command easytier-cli.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    $known = @(
        "C:\ProgramData\EasyTier\bin\easytier-cli.exe"
    )
    foreach ($path in $known) {
        if (Test-Path -LiteralPath $path) {
            return $path
        }
    }

    $packageRoot = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages"
    if (Test-Path -LiteralPath $packageRoot) {
        $candidate = Get-ChildItem -LiteralPath $packageRoot -Recurse -File `
            -Filter "easytier-cli.exe" -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($candidate) {
            return $candidate.FullName
        }
    }
    return $null
}

function Get-EasyTierRouteQuality {
    param([string]$OverlayAddress)

    $cli = Get-EasyTierCliPath
    if (-not $cli) {
        return [pscustomobject]@{
            Mode = "unknown"
            LatencyMs = $null
            Detail = "easytier-cli not found"
        }
    }

    try {
        $routeJson = & $cli -o json --no-trunc route 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($routeJson)) {
            throw "easytier-cli route failed"
        }
        $peerJson = & $cli -o json --no-trunc peer 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($peerJson)) {
            throw "easytier-cli peer failed"
        }

        $routes = @($routeJson | ConvertFrom-Json)
        $peers = @($peerJson | ConvertFrom-Json)
        $route = $routes |
            Where-Object {
                $_.ipv4 -and ([string]$_.ipv4).Split("/")[0] -eq $OverlayAddress
            } |
            Select-Object -First 1
        $peer = $peers |
            Where-Object {
                $_.ipv4 -and ([string]$_.ipv4).Split("/")[0] -eq $OverlayAddress
            } |
            Select-Object -First 1
        if (-not $route) {
            throw "route not found for $OverlayAddress"
        }
        if (-not $peer) {
            throw "peer not found for $OverlayAddress"
        }

        $pathLength = [int]$route.path_len
        $peerCost = [string]$peer.cost
        $routeDirect = (
            [string]$route.next_hop_hostname -eq "DIRECT" -and
            [string]$route.next_hop_ipv4 -eq "DIRECT"
        )
        $peerDirect = $peerCost -eq "p2p"
        $direct = $peerDirect -and $routeDirect
        return [pscustomobject]@{
            Mode = if ($direct) { "direct" } else { "relay" }
            LatencyMs = [math]::Round([double]$route.path_latency, 1)
            Detail = "peer_cost=$peerCost path_len=$pathLength next_hop=$($route.next_hop_hostname)"
        }
    }
    catch {
        return [pscustomobject]@{
            Mode = "unknown"
            LatencyMs = $null
            Detail = $_.Exception.Message
        }
    }
}

function Get-RemoteToken {
    param(
        [string]$TargetName,
        [hashtable]$Definition,
        [hashtable]$Candidate
    )

    $options = Get-SshOptions -TargetName $TargetName -UserName $Definition.User
    $destination = "$($Definition.User)@$($Candidate.Address)"
    $logRoot = Join-Path $env:LOCALAPPDATA "CodexRemote\logs"
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    $tokenId = [guid]::NewGuid().ToString("N")
    $stdinPath = Join-Path $logRoot "token-$tokenId.stdin"
    $stdoutPath = Join-Path $logRoot "token-$tokenId.out"
    $stderrPath = Join-Path $logRoot "token-$tokenId.err"
    [IO.File]::WriteAllText($stdinPath, "", (New-Object Text.UTF8Encoding($false)))
    $arguments = $options + @(
        $destination
        "cmd.exe"
        "/c"
        "type $script:RemoteTokenPath"
    )
    try {
        $process = Start-Process `
            -FilePath $script:SshExe `
            -ArgumentList $arguments `
            -WindowStyle Hidden `
            -RedirectStandardInput $stdinPath `
            -RedirectStandardOutput $stdoutPath `
            -RedirectStandardError $stderrPath `
            -Wait `
            -PassThru
        $token = [string](Get-Content -LiteralPath $stdoutPath -Raw -ErrorAction SilentlyContinue)
    }
    finally {
        Remove-Item -LiteralPath $stdinPath, $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
    $token = $token.Trim()
    if ($process.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
        throw "Unable to read app-server token through $($Candidate.Name) ($($Candidate.Address))"
    }
    return $token
}

function Measure-HttpHealth {
    param(
        [string]$Url,
        [int]$TimeoutSeconds = 2
    )

    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $response = Invoke-WebRequest `
            -Uri $Url `
            -UseBasicParsing `
            -NoProxy `
            -TimeoutSec $TimeoutSeconds
        $watch.Stop()
        return [pscustomobject]@{
            Success = ($response.StatusCode -eq 200)
            StatusCode = [int]$response.StatusCode
            Milliseconds = [math]::Round($watch.Elapsed.TotalMilliseconds, 1)
            Error = $null
        }
    }
    catch {
        return [pscustomobject]@{
            Success = $false
            StatusCode = $null
            Milliseconds = $null
            Error = $_.Exception.Message
        }
    }
}

function Start-ProbeTunnel {
    param(
        [string]$TargetName,
        [hashtable]$Definition,
        [hashtable]$Candidate,
        [int]$WaitMilliseconds = 8000
    )

    $localPort = Get-FreeLoopbackPort
    $options = Get-SshOptions -TargetName $TargetName -UserName $Definition.User
    $destination = "$($Definition.User)@$($Candidate.Address)"
    $arguments = @(
        "-N"
        "-o", "ExitOnForwardFailure=yes"
        "-L", "127.0.0.1:${localPort}:127.0.0.1:18765"
    ) + $options + @($destination)

    $logRoot = Join-Path $env:LOCALAPPDATA "CodexRemote\logs"
    New-Item -ItemType Directory -Force -Path $logRoot | Out-Null
    $logId = [guid]::NewGuid().ToString("N")
    $stdoutPath = Join-Path $logRoot "ssh-$logId.out.log"
    $stderrPath = Join-Path $logRoot "ssh-$logId.err.log"
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process `
        -FilePath $script:SshExe `
        -ArgumentList $arguments `
        -WindowStyle Hidden `
        -RedirectStandardOutput $stdoutPath `
        -RedirectStandardError $stderrPath `
        -PassThru

    $deadline = [DateTime]::UtcNow.AddMilliseconds($WaitMilliseconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($process.HasExited) {
            $errorText = [string](Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue)
            return [pscustomobject]@{
                Success = $false
                Process = $null
                LocalPort = $null
                Endpoint = $null
                Milliseconds = $null
                Error = "ssh exited with code $($process.ExitCode): $($errorText.Trim())"
                LogPath = $stderrPath
            }
        }
        $health = Measure-HttpHealth `
            -Url "http://127.0.0.1:$localPort/readyz" `
            -TimeoutSeconds 1
        if ($health.Success) {
            $watch.Stop()
            return [pscustomobject]@{
                Success = $true
                Process = $process
                LocalPort = $localPort
                Endpoint = "ws://127.0.0.1:$localPort"
                Milliseconds = [math]::Round($watch.Elapsed.TotalMilliseconds, 1)
                Error = $null
                LogPath = $stderrPath
            }
        }
        Start-Sleep -Milliseconds 250
    }

    if (-not $process.HasExited) {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{
        Success = $false
        Process = $null
        LocalPort = $null
        Endpoint = $null
        Milliseconds = $null
        Error = "tunnel did not become ready: $(([string](Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue)).Trim())"
        LogPath = $stderrPath
    }
}

function Stop-ProbeTunnel {
    param($Tunnel)
    if ($Tunnel -and $Tunnel.Process -and -not $Tunnel.Process.HasExited) {
        Stop-Process -Id $Tunnel.Process.Id -Force -ErrorAction SilentlyContinue
    }
}

function Get-LocalNetworkSnapshot {
    $addresses = @(
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object {
                $_.IPAddress -ne "127.0.0.1" -and
                $_.IPAddress -notlike "169.254.*" -and
                $_.InterfaceAlias -notlike "*Loopback*"
            } |
            Select-Object InterfaceAlias, IPAddress, PrefixLength
    )
    $defaultRoutes = @(
        Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "0.0.0.0/0" `
            -ErrorAction SilentlyContinue |
            Select-Object InterfaceAlias, NextHop, RouteMetric
    )
    return [pscustomobject]@{
        Addresses = $addresses
        DefaultRoutes = $defaultRoutes
    }
}

function Get-CodexExecutable {
    $command = Get-Command codex.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }
    $fallback = Join-Path $env:LOCALAPPDATA "Programs\OpenAI\Codex\bin\codex.exe"
    if (Test-Path -LiteralPath $fallback) {
        return $fallback
    }

    $standaloneCurrent = Join-Path $HOME ".codex\packages\standalone\current"
    if (Test-Path -LiteralPath $standaloneCurrent) {
        $item = Get-Item -LiteralPath $standaloneCurrent -Force
        $target = @($item.Target) | Select-Object -First 1
        if ($target) {
            $releaseCodex = Join-Path $target "bin\codex.exe"
            if (Test-Path -LiteralPath $releaseCodex) {
                return $releaseCodex
            }
        }
    }
    throw "codex.exe not found"
}

function Resolve-Target {
    param(
        [string]$TargetName,
        [bool]$ShowDoctor
    )

    $targetKey = $TargetName.ToLowerInvariant()
    if (-not $script:Targets.ContainsKey($targetKey)) {
        throw "Unknown target '$TargetName'. Available: $($script:Targets.Keys -join ', ')"
    }
    $definition = $script:Targets[$targetKey]
    $localRole = Get-LocalMachineRole
    $network = Get-LocalNetworkSnapshot
    $local = $localRole -eq $targetKey

    if ($local -or $RouteMode -eq "local") {
        if (-not $local) {
            throw "RouteMode=local requires the target to be the current machine"
        }
        $health = Measure-HttpHealth -Url "http://127.0.0.1:18765/readyz"
        if (-not $health.Success) {
            throw "Local app-server is not ready at 127.0.0.1:18765"
        }
        $token = [IO.File]::ReadAllText($script:LocalTokenPath).Trim()
        return [pscustomobject]@{
            Target = $targetKey
            RouteName = "local"
            RouteAddress = "127.0.0.1"
            Endpoint = "ws://127.0.0.1:18765"
            Token = $token
            Tunnel = $null
            EtMode = "local"
            EtLatencyMs = 0
            ProbeLatencyMs = $health.Milliseconds
            Reason = "target is the current machine"
            DoctorLines = @("local app-server health: $($health.StatusCode)")
        }
    }

    $overlayCandidate = $definition.Candidates |
        Where-Object { $_.Kind -eq "overlay" } |
        Select-Object -First 1
    $physicalCandidates = @(
        $definition.Candidates |
            Where-Object { $_.Kind -eq "physical" }
    )
    $doctorLines = [System.Collections.Generic.List[string]]::new()
    $doctorLines.Add("target: $targetKey")
    $doctorLines.Add("local role: $(if ($localRole) { $localRole } else { 'unknown' })")
    $doctorLines.Add(
        "local addresses: " +
        (($network.Addresses | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ", ")
    )
    $doctorLines.Add(
        "default routes: " +
        (($network.DefaultRoutes | ForEach-Object { "$($_.NextHop) via $($_.InterfaceAlias)" }) -join ", ")
    )

    $etQuality = Get-EasyTierRouteQuality -OverlayAddress $definition.OverlayAddress
    $doctorLines.Add("EasyTier: $($etQuality.Mode), latency=$($etQuality.LatencyMs)ms, $($etQuality.Detail)")

    $etTunnel = $null
    $etTcp = Test-TcpPort -Address $overlayCandidate.Address -Port 22
    $doctorLines.Add(
        "overlay SSH: success=$($etTcp.Success), latency=$($etTcp.Milliseconds)ms, error=$($etTcp.Error)"
    )
    if ($etTcp.Success) {
        $etTunnel = Start-ProbeTunnel `
            -TargetName $targetKey `
            -Definition $definition `
            -Candidate $overlayCandidate
        $doctorLines.Add(
            "overlay tunnel: success=$($etTunnel.Success), latency=$($etTunnel.Milliseconds)ms, error=$($etTunnel.Error)"
        )
    }

    $directWss = $null
    if ($definition.DirectHealth) {
        $directHealth = Measure-HttpHealth -Url $definition.DirectHealth
        if ($directHealth.Success) {
            $directWss = [pscustomobject]@{
                Endpoint = $definition.DirectWss
                Latency = $directHealth.Milliseconds
                Candidate = $overlayCandidate
            }
        }
        $doctorLines.Add(
            "direct WSS: success=$($directHealth.Success), status=$($directHealth.StatusCode), latency=$($directHealth.Milliseconds)ms, error=$($directHealth.Error)"
        )
    }

    $physicalResults = [System.Collections.Generic.List[object]]::new()
    if ($RouteMode -ne "et") {
        foreach ($candidate in $physicalCandidates) {
            $tcp = Test-TcpPort -Address $candidate.Address -Port 22
            $doctorLines.Add(
                "physical $($candidate.Name) $($candidate.Address): success=$($tcp.Success), latency=$($tcp.Milliseconds)ms, error=$($tcp.Error)"
            )
            if ($tcp.Success) {
                $physicalResults.Add([pscustomobject]@{
                    Candidate = $candidate
                    TcpLatency = $tcp.Milliseconds
                })
            }
        }
    }

    $physicalTunnel = $null
    $physicalCandidate = $null
    $physicalTcpLatency = $null
    $etUsable = ($etTunnel -and $etTunnel.Success) -or $directWss
    if (
        $physicalResults.Count -gt 0 -and
        $RouteMode -eq "auto" -and
        $etQuality.Mode -eq "direct" -and
        $etUsable -and
        -not $Optimize
    ) {
        $doctorLines.Add(
            "physical tunnel probes skipped because EasyTier is direct; use -Optimize to compare"
        )
    }
    elseif ($physicalResults.Count -gt 0) {
        foreach ($result in ($physicalResults | Sort-Object TcpLatency)) {
            $tunnel = Start-ProbeTunnel `
                -TargetName $targetKey `
                -Definition $definition `
                -Candidate $result.Candidate
            $doctorLines.Add(
                "physical tunnel $($result.Candidate.Name) $($result.Candidate.Address): success=$($tunnel.Success), latency=$($tunnel.Milliseconds)ms, error=$($tunnel.Error)"
            )
            if ($tunnel.Success) {
                $physicalTunnel = $tunnel
                $physicalCandidate = $result.Candidate
                $physicalTcpLatency = $result.TcpLatency
                break
            }
        }
    }

    $choosePhysical = $false
    if ($physicalTunnel) {
        if ($RouteMode -eq "physical") {
            $choosePhysical = $true
        }
        elseif ($RouteMode -eq "auto") {
            $choosePhysical = $etQuality.Mode -ne "direct"
            if (
                -not $choosePhysical -and
                $Optimize -and
                $etTcp.Success -and
                $null -ne $physicalTcpLatency -and
                ($physicalTcpLatency + 10) -lt $etTcp.Milliseconds
            ) {
                $choosePhysical = $true
            }
        }
    }

    $choice = $null
    if ($choosePhysical) {
        $choice = [pscustomobject]@{
            RouteName = "physical-$($physicalCandidate.Name)"
            RouteAddress = $physicalCandidate.Address
            Endpoint = $physicalTunnel.Endpoint
            Tunnel = $physicalTunnel
            TunnelCandidate = $physicalCandidate
            ProbeLatencyMs = $physicalTunnel.Milliseconds
            Reason = if ($etQuality.Mode -eq "direct") {
                "physical route selected by -Optimize because its TCP latency is materially lower"
            }
            else {
                "physical route selected because EasyTier path is $($etQuality.Mode)"
            }
        }
        if ($etTunnel) {
            Stop-ProbeTunnel -Tunnel $etTunnel
        }
    }
    elseif ($etQuality.Mode -eq "direct" -and $directWss) {
        $choice = [pscustomobject]@{
            RouteName = "direct-wss"
            RouteAddress = $overlayCandidate.Address
            Endpoint = $directWss.Endpoint
            Tunnel = $null
            TunnelCandidate = $null
            ProbeLatencyMs = $directWss.Latency
            Reason = "EasyTier is direct and Caddy WSS is healthy"
        }
        Stop-ProbeTunnel -Tunnel $etTunnel
        Stop-ProbeTunnel -Tunnel $physicalTunnel
    }
    elseif ($etTunnel -and $etTunnel.Success) {
        $choice = [pscustomobject]@{
            RouteName = "overlay"
            RouteAddress = $overlayCandidate.Address
            Endpoint = $etTunnel.Endpoint
            Tunnel = $etTunnel
            TunnelCandidate = $overlayCandidate
            ProbeLatencyMs = $etTunnel.Milliseconds
            Reason = "overlay route is the best verified route"
        }
        Stop-ProbeTunnel -Tunnel $physicalTunnel
    }
    elseif ($directWss) {
        $choice = [pscustomobject]@{
            RouteName = "direct-wss"
            RouteAddress = $overlayCandidate.Address
            Endpoint = $directWss.Endpoint
            Tunnel = $null
            TunnelCandidate = $null
            ProbeLatencyMs = $directWss.Latency
            Reason = "direct WSS is healthy"
        }
        Stop-ProbeTunnel -Tunnel $physicalTunnel
    }
    elseif ($physicalTunnel) {
        $choice = [pscustomobject]@{
            RouteName = "physical-$($physicalCandidate.Name)"
            RouteAddress = $physicalCandidate.Address
            Endpoint = $physicalTunnel.Endpoint
            Tunnel = $physicalTunnel
            TunnelCandidate = $physicalCandidate
            ProbeLatencyMs = $physicalTunnel.Milliseconds
            Reason = "physical route is the only verified route"
        }
    }

    if (-not $choice) {
        Stop-ProbeTunnel -Tunnel $etTunnel
        Stop-ProbeTunnel -Tunnel $physicalTunnel
        throw ("No usable route to $targetKey`n" + ($doctorLines -join "`n"))
    }

    Stop-ProbeTunnel -Tunnel $etTunnel
    Stop-ProbeTunnel -Tunnel $physicalTunnel

    $tokenCandidate = $overlayCandidate
    if ($choice.RouteName -like "physical-*") {
        $tokenCandidate = $physicalCandidate
    }
    $token = Get-RemoteToken `
        -TargetName $targetKey `
        -Definition $definition `
        -Candidate $tokenCandidate

    $finalTunnel = $null
    $finalEndpoint = $choice.Endpoint
    if ($choice.TunnelCandidate) {
        $finalTunnel = Start-ProbeTunnel `
            -TargetName $targetKey `
            -Definition $definition `
            -Candidate $choice.TunnelCandidate
        if (-not $finalTunnel.Success) {
            throw "Selected route could not be reopened: $($finalTunnel.Error)"
        }
        $finalEndpoint = $finalTunnel.Endpoint
    }

    return [pscustomobject]@{
        Target = $targetKey
        RouteName = $choice.RouteName
        RouteAddress = $choice.RouteAddress
        Endpoint = $finalEndpoint
        Token = $token
        Tunnel = $finalTunnel
        EtMode = $etQuality.Mode
        EtLatencyMs = $etQuality.LatencyMs
        ProbeLatencyMs = $choice.ProbeLatencyMs
        Reason = $choice.Reason
        DoctorLines = $doctorLines
    }
}

function Show-TargetList {
    foreach ($name in $script:Targets.Keys | Sort-Object) {
        $definition = $script:Targets[$name]
        $routes = ($definition.Candidates | ForEach-Object { "$($_.Name)=$($_.Address)" }) -join ", "
        Write-Output "$name`t$routes"
    }
}

if ($Help) {
    @(
        "Usage:"
        "  codex-wkpc [codex arguments...]"
        "  codex-wkwj [codex arguments...]"
        "  codex-ct01 [codex arguments...]"
        "  codex-ct02 [codex arguments...]"
        "  codex-remote <target> [codex arguments...]"
        "  codex-remote <target> --doctor [-RouteMode auto|et|physical|local] [-Optimize]"
        "  codex-remote --list"
        ""
        "Targets: wkpc, wkwj, ct01, ct02"
        ""
        "Route modes:"
        "  auto      Prefer direct EasyTier; use physical routes when EasyTier is relayed."
        "  et        Force the EasyTier route."
        "  physical  Prefer verified physical routes."
        "  local     Require the target to be the current machine."
        ""
        "-Optimize compares physical routes even when EasyTier is direct."
    ) | ForEach-Object { Write-Output $_ }
    exit 0
}

if ($List -or [string]::IsNullOrWhiteSpace($Target)) {
    Show-TargetList
    exit 0
}

$resolved = $null
try {
    $resolved = Resolve-Target -TargetName $Target -ShowDoctor $Doctor
    Write-Status (
        "codex-remote: {0} via {1} ({2}), health={3}ms" -f `
            $resolved.Target, `
            $resolved.RouteName, `
            $resolved.RouteAddress, `
            $resolved.ProbeLatencyMs
    )
    if ($Doctor) {
        $resolved.DoctorLines | ForEach-Object { Write-Output $_ }
        Write-Output "selected: $($resolved.RouteName), $($resolved.Reason)"
        return
    }

    $codex = Get-CodexExecutable
    $tokenVariable = "CODEX_REMOTE_TOKEN_" + [guid]::NewGuid().ToString("N")
    [Environment]::SetEnvironmentVariable($tokenVariable, $resolved.Token, "Process")
    try {
        $invokeArguments = @(
            "--remote", $resolved.Endpoint
            "--remote-auth-token-env", $tokenVariable
        ) + @($CodexArguments | Where-Object { $null -ne $_ })
        & $codex @invokeArguments
        exit $LASTEXITCODE
    }
    finally {
        [Environment]::SetEnvironmentVariable($tokenVariable, $null, "Process")
    }
}
finally {
    if ($resolved -and $resolved.Tunnel) {
        Stop-ProbeTunnel -Tunnel $resolved.Tunnel
    }
}
