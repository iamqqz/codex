[CmdletBinding()]
param(
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$distRoot = Join-Path $repoRoot "dist"
$tempRoot = Join-Path $distRoot "ops\temp"

function Assert-WorkspacePath {
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($repoRoot + "\", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to clean a path outside the repository: $fullPath"
    }
    return $fullPath
}

function Remove-DisposableDirectory {
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $fullPath = Assert-WorkspacePath -Path $Path
    if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
        return
    }
    $item = Get-Item -LiteralPath $fullPath -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing to recursively clean a reparse point: $fullPath"
    }
    if ($DryRun) {
        Write-Host "Would remove $([System.IO.Path]::GetRelativePath($repoRoot, $fullPath))"
        return
    }
    Write-Host "Removing $([System.IO.Path]::GetRelativePath($repoRoot, $fullPath))"
    Remove-Item -LiteralPath $fullPath -Recurse -Force
}

foreach ($relativePath in @(
    "codex-rs\target\debug",
    "codex-rs\target\release",
    "codex-rs\target-cargo-home\stable-release-target"
)) {
    Remove-DisposableDirectory -Path (Join-Path $repoRoot $relativePath)
}

if (Test-Path -LiteralPath $tempRoot -PathType Container) {
    $cutoff = [DateTime]::UtcNow.AddHours(-12)
    foreach ($entry in @(Get-ChildItem -LiteralPath $tempRoot -Force | Where-Object {
        $_.Name -match '^(cargo-metadata|release-build)-' -and $_.LastWriteTimeUtc -lt $cutoff
    })) {
        Remove-DisposableDirectory -Path $entry.FullName
    }
}

if (Test-Path -LiteralPath $distRoot -PathType Container) {
    foreach ($entry in @(Get-ChildItem -LiteralPath $distRoot -Directory -Force | Where-Object {
        $_.Name -match '^\.stable-release-\d+-\d{8}-\d{6}$'
    })) {
        Remove-DisposableDirectory -Path $entry.FullName
    }
}
