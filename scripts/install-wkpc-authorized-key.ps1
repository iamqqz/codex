[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PublicKeyBase64
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$key = [System.Text.Encoding]::UTF8.GetString(
    [Convert]::FromBase64String($PublicKeyBase64)
).Trim()
if (-not $key.StartsWith('from="') -or $key -notmatch "\s(ssh-ed25519|ssh-rsa)\s") {
    throw "The supplied authorized_keys entry is not a restricted SSH public key."
}

$authorizedKeys = "C:\ProgramData\ssh\administrators_authorized_keys"
New-Item -ItemType File -Force -Path $authorizedKeys | Out-Null

$lines = @([System.IO.File]::ReadAllLines($authorizedKeys))
$filtered = @($lines | Where-Object { $_ -notmatch "codex-agent-wkpc-global" })
$filtered += $key
$newText = (($filtered | Where-Object { $_ -ne "" }) -join "`r`n") + "`r`n"
[System.IO.File]::WriteAllText(
    $authorizedKeys,
    $newText,
    (New-Object System.Text.UTF8Encoding($false))
)

& icacls $authorizedKeys `
    /inheritance:r `
    /grant "*S-1-5-18:(F)" `
    "BUILTIN\Administrators:(F)" | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Could not restore ACLs on $authorizedKeys."
}

Write-Output "wkpc global key authorized."
