# PROMETHEUS - create desktop / Start-menu shortcuts for the offline console.
#
# Run once (no admin needed):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\make_shortcuts.ps1
#
# A .lnk cannot be created from bash reliably, so this script uses the Windows
# Scripting Host COM object. It only creates shortcuts; it never launches the
# console or changes settings.

param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = "Stop"
$bat = Join-Path $Root "start_prometheus_ui.bat"
if (-not (Test-Path $bat)) {
    Write-Error "start_prometheus_ui.bat not found under $Root"
    exit 1
}

$shell = New-Object -ComObject WScript.Shell
$targets = @(
    [System.Environment]::GetFolderPath("Desktop"),
    (Join-Path ([System.Environment]::GetFolderPath("StartMenu")) "Programs")
)

foreach ($dir in $targets) {
    if (-not (Test-Path $dir)) { continue }
    $lnkPath = Join-Path $dir "PROMETHEUS Console.lnk"
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath = $bat
    $lnk.WorkingDirectory = $Root
    $lnk.Description = "PROMETHEUS offline read-only observation console"
    $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
    $lnk.WindowStyle = 1
    $lnk.Save()
    Write-Host "[OK] $lnkPath"
}

Write-Host ""
Write-Host "Taskbar pinning is a user action: right-click the new shortcut"
Write-Host "-> 'Pin to taskbar' (or 'Pin to Start')."
