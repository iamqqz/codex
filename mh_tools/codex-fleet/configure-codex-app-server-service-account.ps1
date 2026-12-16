# Run the Codex app-server NSSM service under a specific interactive user account.
[CmdletBinding()]
param(
    [ValidateSet("Auto", "wkpc", "wkwj")]
    [string]$Machine = "Auto",

    [string]$ServiceName,

    [string]$Account,

    [string]$UserTaskName,

    [ValidateRange(1, 65535)]
    [int]$Port = 18765,

    [switch]$ReuseConfiguredCredential,

    [switch]$SkipCutover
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

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-AppServerListener {
    $connection = Get-NetTCPConnection `
        -State Listen `
        -LocalPort $Port `
        -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $connection) {
        return $null
    }

    $process = Get-CimInstance `
        -ClassName Win32_Process `
        -Filter "ProcessId=$($connection.OwningProcess)"
    $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner
    [pscustomobject]@{
        ProcessId = [int]$process.ProcessId
        Name = $process.Name
        CommandLine = $process.CommandLine
        Owner = "$($owner.Domain)\$($owner.User)"
        SessionId = [int]$process.SessionId
    }
}

function Wait-PortAvailable {
    param([int]$TimeoutSeconds = 20)

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (-not (Get-AppServerListener)) {
            return
        }
        Start-Sleep -Milliseconds 250
    }

    $listener = Get-AppServerListener
    throw (
        "Port $Port is still occupied by process " +
        "$($listener.ProcessId) ($($listener.Name), $($listener.Owner))."
    )
}

function Restore-UserTask {
    param([string]$Reason)

    $task = Get-ScheduledTask -TaskName $UserTaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return
    }
    Enable-ScheduledTask -TaskName $UserTaskName -ErrorAction SilentlyContinue | Out-Null
    Start-ScheduledTask -TaskName $UserTaskName -ErrorAction SilentlyContinue
    Write-Warning "$Reason Restored user task $UserTaskName."
}

function Grant-ServiceLogonRight {
    param([string]$Sid)

    if (-not ("CodexLocalSecurityPolicy" -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

public static class CodexLocalSecurityPolicy
{
    private const uint POLICY_ALL_ACCESS = 0x00F0FFF;

    [StructLayout(LayoutKind.Sequential)]
    private struct LSA_UNICODE_STRING
    {
        public ushort Length;
        public ushort MaximumLength;
        public IntPtr Buffer;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct LSA_OBJECT_ATTRIBUTES
    {
        public int Length;
        public IntPtr RootDirectory;
        public IntPtr ObjectName;
        public uint Attributes;
        public IntPtr SecurityDescriptor;
        public IntPtr SecurityQualityOfService;
    }

    [DllImport("advapi32.dll")]
    private static extern uint LsaOpenPolicy(
        IntPtr systemName,
        ref LSA_OBJECT_ATTRIBUTES objectAttributes,
        uint desiredAccess,
        out IntPtr policyHandle);

    [DllImport("advapi32.dll")]
    private static extern uint LsaAddAccountRights(
        IntPtr policyHandle,
        byte[] accountSid,
        LSA_UNICODE_STRING[] userRights,
        uint countOfRights);

    [DllImport("advapi32.dll")]
    private static extern uint LsaClose(IntPtr objectHandle);

    [DllImport("advapi32.dll")]
    private static extern uint LsaNtStatusToWin32Error(uint status);

    public static void AddAccountRight(string sidString, string right)
    {
        var sid = new SecurityIdentifier(sidString);
        var sidBytes = new byte[sid.BinaryLength];
        sid.GetBinaryForm(sidBytes, 0);

        var attributes = new LSA_OBJECT_ATTRIBUTES
        {
            Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES))
        };

        IntPtr policyHandle;
        uint status = LsaOpenPolicy(
            IntPtr.Zero,
            ref attributes,
            POLICY_ALL_ACCESS,
            out policyHandle);
        ThrowIfError(status, "LsaOpenPolicy");

        IntPtr rightBuffer = IntPtr.Zero;
        try
        {
            rightBuffer = Marshal.StringToHGlobalUni(right);
            var rights = new[]
            {
                new LSA_UNICODE_STRING
                {
                    Length = (ushort)(right.Length * 2),
                    MaximumLength = (ushort)((right.Length + 1) * 2),
                    Buffer = rightBuffer
                }
            };
            status = LsaAddAccountRights(policyHandle, sidBytes, rights, 1);
            ThrowIfError(status, "LsaAddAccountRights");
        }
        finally
        {
            if (rightBuffer != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(rightBuffer);
            }
            LsaClose(policyHandle);
        }
    }

    private static void ThrowIfError(uint status, string operation)
    {
        if (status == 0)
        {
            return;
        }
        int error = (int)LsaNtStatusToWin32Error(status);
        throw new Win32Exception(error, operation + " failed");
    }
}
'@
    }

    [CodexLocalSecurityPolicy]::AddAccountRight($Sid, "SeServiceLogonRight")
    Write-Output "SeServiceLogonRight is assigned to $Sid."
}

if (-not (Test-Administrator)) {
    throw "This script requires an elevated PowerShell session."
}

$machineRole = Get-MachineRole
if ([string]::IsNullOrWhiteSpace($ServiceName)) {
    $ServiceName = "CodexAppServer-$machineRole"
}
if ([string]::IsNullOrWhiteSpace($Account)) {
    $Account = "$env:USERDOMAIN\$env:USERNAME"
}
if ([string]::IsNullOrWhiteSpace($UserTaskName)) {
    $UserTaskName = "CodexAppServer-$machineRole-user"
}

$service = Get-CimInstance `
    -ClassName Win32_Service `
    -Filter "Name='$ServiceName'" `
    -ErrorAction Stop
if (-not $service) {
    throw "Service not found: $ServiceName"
}

$expectedSid = [Security.Principal.NTAccount]::new($Account).Translate(
    [Security.Principal.SecurityIdentifier]
)

if ($ReuseConfiguredCredential) {
    try {
        $configuredSid = [Security.Principal.NTAccount]::new(
            [string]$service.StartName
        ).Translate([Security.Principal.SecurityIdentifier])
    }
    catch {
        throw "Configured service account '$($service.StartName)' could not be resolved."
    }
    if ($configuredSid.Value -ne $expectedSid.Value) {
        throw (
            "ReuseConfiguredCredential requires service account $Account, " +
            "but $ServiceName is configured for $($service.StartName)."
        )
    }
}

if (-not $ReuseConfiguredCredential) {
    $credential = Get-Credential `
        -UserName $Account `
        -Message (
            "Enter the Windows password for $Account. " +
            "The password is sent only to Windows Service Manager and is not written to disk, " +
            "the repository, or logs."
        )
    $credentialSid = [Security.Principal.NTAccount]::new(
        $credential.UserName
    ).Translate([Security.Principal.SecurityIdentifier])
    if ($credentialSid.Value -ne $expectedSid.Value) {
        throw "Credential account $($credential.UserName) does not match $Account."
    }

    $passwordPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR(
        $credential.Password
    )
    $plainPassword = $null
    try {
        $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR(
            $passwordPointer
        )
        $changeResult = Invoke-CimMethod `
            -InputObject $service `
            -MethodName Change `
            -Arguments @{
                StartName = $Account
                StartPassword = $plainPassword
                StartMode = "Automatic"
            }
    }
    finally {
        if ($passwordPointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordPointer)
        }
        $plainPassword = $null
        $credential = $null
    }

    if ($changeResult.ReturnValue -ne 0) {
        throw "Win32_Service.Change failed with return value $($changeResult.ReturnValue)."
    }
}

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$ServiceName'"
Write-Output "Service account is $($service.StartName)."
Write-Output "StartMode=$($service.StartMode)"
Grant-ServiceLogonRight -Sid $expectedSid.Value

if ($SkipCutover) {
    Write-Output "SkipCutover specified; service was not restarted."
    return
}

if ($service.State -ne "Stopped") {
    Stop-Service -Name $ServiceName -ErrorAction Stop
    (Get-Service -Name $ServiceName).WaitForStatus(
        [System.ServiceProcess.ServiceControllerStatus]::Stopped,
        [TimeSpan]::FromSeconds(20)
    )
}

$task = Get-ScheduledTask -TaskName $UserTaskName -ErrorAction SilentlyContinue
if ($task) {
    Write-Output "Stopping and disabling user task $UserTaskName."
    Disable-ScheduledTask -TaskName $UserTaskName -ErrorAction Stop | Out-Null
    if ($task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $UserTaskName -ErrorAction Stop
    }
}

try {
    Wait-PortAvailable
    Start-Service -Name $ServiceName -ErrorAction Stop
    (Get-Service -Name $ServiceName).WaitForStatus(
        [System.ServiceProcess.ServiceControllerStatus]::Running,
        [TimeSpan]::FromSeconds(20)
    )

    $ready = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $status = & curl.exe `
            -s `
            -o NUL `
            -w "%{http_code}" `
            "http://127.0.0.1:$Port/readyz"
        if ($LASTEXITCODE -eq 0 -and [string]$status -eq "200") {
            $ready = $true
            break
        }
    }
    if (-not $ready) {
        throw "Service did not become ready at http://127.0.0.1:$Port/readyz."
    }

    $listener = Get-AppServerListener
    if ($listener.Owner -ine $Account) {
        throw "App-server is owned by $($listener.Owner), expected $Account."
    }
    Write-Output (
        "App-server is ready as $($listener.Owner) " +
        "(PID $($listener.ProcessId), session $($listener.SessionId))."
    )
}
catch {
    $failure = $_
    Stop-Service -Name $ServiceName -ErrorAction SilentlyContinue
    Restore-UserTask -Reason "Service cutover failed: $($failure.Exception.Message)"
    throw $failure
}
