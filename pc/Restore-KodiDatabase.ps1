#Requires -Version 5.1
<#
.SYNOPSIS
  Restores the Kodi library from a backup.

.DESCRIPTION
  Restores the library databases (MyVideos*, MyMusic*) from a backup. The control database
  (kodi_shared: TVs, safeguards, schedules) is left as it is, so an old backup never brings back an
  old schema. A backup of the current state is always taken first and is never removed automatically.
  Without parameters it asks which backup to restore; the dashboard calls it with -Name and -Yes.
#>
[CmdletBinding()]
param(
    [string]$Name,
    [switch]$Yes
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$Root = $script:KslRoot
$interactive = -not $Yes
function Pause-IfInteractive { if ($interactive) { Read-Host 'Press Enter to close' | Out-Null } }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Run as Administrator.' -ForegroundColor Red; Pause-IfInteractive; exit 1 }

$backups = @(Get-ChildItem (Join-Path $Root 'backups') -Filter '*.zip' | Sort-Object Name -Descending)
if (-not $backups) { Write-Host 'No backups found.'; Pause-IfInteractive; exit 1 }

if ($Name) {
    $chosen = $backups | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if (-not $chosen) { Write-Host "Backup not found: $Name" -ForegroundColor Red; exit 1 }
} else {
    Write-Host 'Available backups:'
    for ($i = 0; $i -lt [Math]::Min($backups.Count, 40); $i++) {
        Write-Host ("  [{0,2}] {1}  ({2:N1} MB)" -f ($i + 1), $backups[$i].BaseName, ($backups[$i].Length / 1MB))
    }
    $n = Read-Host 'Number of the backup to restore (Enter to cancel)'
    if (-not $n) { exit 0 }
    $chosen = $backups[[int]$n - 1]
}

$tmp = Join-Path $Root ('restore-' + [guid]::NewGuid().ToString('N'))
Expand-Archive $chosen.FullName -DestinationPath $tmp
$files = @(Get-ChildItem $tmp -Filter '*.sql' | Where-Object { $_.BaseName -match '^(?i)(myvideos|mymusic)\d+$' })
if (-not $files) { Remove-Item $tmp -Recurse -Force; Write-Host 'That backup has no library databases.' -ForegroundColor Red; exit 1 }

if ($interactive) {
    Write-Host "`nWill restore: $(($files | ForEach-Object BaseName) -join ', ')  from  $($chosen.BaseName)" -ForegroundColor Yellow
    Write-Host 'IMPORTANT: close Kodi on ALL TVs before continuing.' -ForegroundColor Yellow
    if ((Read-Host 'Type RESTORE to continue') -cne 'RESTORE') {
        Remove-Item $tmp -Recurse -Force; Write-Host 'Cancelled.'; exit 0
    }
}

try {
    Write-Step 'Backing up the current state'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'Backup-KodiDatabase.ps1') -Reason 'before-restore'
    if ($LASTEXITCODE -ne 0) { throw 'The safety backup failed; restore cancelled.' }

    $bin = Find-MariaDBBin
    $rootCnf = Join-Path $Root 'root.cnf'
    foreach ($f in $files) {
        Write-Step "Restoring $($f.BaseName)"
        Invoke-MariaSql $bin $rootCnf "DROP DATABASE IF EXISTS ``$($f.BaseName)``;" | Out-Null
        Invoke-MariaSql $bin $rootCnf "source $($f.FullName -replace '\\', '/')" | Out-Null
        Write-Ok $f.BaseName
    }
    Add-Content (Join-Path $Root 'agent.log') ("{0}  restored {1}" -f (Get-Date -Format 's'), $chosen.Name)
    Add-Activity $bin $rootCnf 'restore' "Library restored from $($chosen.Name)" ''
    Write-Host "`nRestore complete. You can open Kodi on the TVs again." -ForegroundColor Green
    Pause-IfInteractive
    exit 0
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Pause-IfInteractive
    exit 1
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
