# Create Start Menu and Desktop shortcuts (.lnk) for tfc on Windows.
#
# Usage (from a PowerShell prompt):
#     ./packaging/windows-install.ps1
#     ./packaging/windows-install.ps1 -ExePath "C:\path\to\tfc.exe"
#     ./packaging/windows-install.ps1 -NoDesktop
#
# By default it looks for tfc.exe next to this script's parent directory
# (the repository root) and uses packaging\tfc.ico as the icon.

[CmdletBinding()]
param(
    [string]$ExePath,
    [string]$IconPath,
    [switch]$NoDesktop,
    [switch]$NoStartMenu
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot  = Split-Path -Parent $scriptDir

if (-not $ExePath) {
    $ExePath = Join-Path $repoRoot 'tfc.exe'
}
if (-not $IconPath) {
    $IconPath = Join-Path $scriptDir 'tfc.ico'
}

$ExePath  = (Resolve-Path $ExePath).Path
$IconPath = (Resolve-Path $IconPath).Path

function New-TfcShortcut {
    param([string]$LinkPath)

    $dir = Split-Path -Parent $LinkPath
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($LinkPath)
    $lnk.TargetPath       = $ExePath
    $lnk.WorkingDirectory = Split-Path -Parent $ExePath
    $lnk.IconLocation     = "$IconPath,0"
    $lnk.Description       = 'Typed Forth Calculator'
    $lnk.Save()

    Write-Host "Created $LinkPath"
}

if (-not $NoStartMenu) {
    $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\tfc.lnk'
    New-TfcShortcut -LinkPath $startMenu
}

if (-not $NoDesktop) {
    $desktop = Join-Path ([Environment]::GetFolderPath('Desktop')) 'tfc.lnk'
    New-TfcShortcut -LinkPath $desktop
}
