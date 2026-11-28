#Requires -Version 5.1
<#
.SYNOPSIS
  Restores the Kodi library from a backup.
  Always takes a backup of the current state first (never removed automatically).
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$Root = $script:KslRoot

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Run as Administrator.' -ForegroundColor Red; Read-Host 'Press Enter'; exit 1 }

$backups = @(Get-ChildItem (Join-Path $Root 'backups') -Filter '*.zip' | Sort-Object Name -Descending)
if (-not $backups) { Write-Host 'No backups found.'; Read-Host 'Press Enter'; exit 1 }

Write-Host 'Available backups:'
for ($i = 0; $i -lt [Math]::Min($backups.Count, 40); $i++) {
    Write-Host ("  [{0,2}] {1}  ({2:N1} MB)" -f ($i + 1), $backups[$i].BaseName, ($backups[$i].Length / 1MB))
}
$n = Read-Host 'Number of the backup to restore (Enter to cancel)'
if (-not $n) { exit 0 }
$chosen = $backups[[int]$n - 1]

$tmp = Join-Path $Root ('restore-' + [guid]::NewGuid().ToString('N'))
Expand-Archive $chosen.FullName -DestinationPath $tmp
$files = @(Get-ChildItem $tmp -Filter '*.sql')

Write-Host "`nWill restore: $(($files | ForEach-Object BaseName) -join ', ')  from  $($chosen.BaseName)" -ForegroundColor Yellow
Write-Host 'IMPORTANT: close Kodi on ALL TVs before continuing.' -ForegroundColor Yellow
if ((Read-Host 'Type RESTORE to continue') -cne 'RESTORE') {
    Remove-Item $tmp -Recurse -Force; Write-Host 'Cancelled.'; exit 0
}

Write-Step 'Backing up the current state'
& (Join-Path $Root 'Backup-KodiDatabase.ps1') -Reason 'before-restore'
if ($LASTEXITCODE -ne 0) { Remove-Item $tmp -Recurse -Force; throw 'The safety backup failed; restore cancelled.' }

$bin = Find-MariaDBBin
$rootCnf = Join-Path $Root 'root.cnf'
try {
    foreach ($f in $files) {
        Write-Step "Restoring $($f.BaseName)"
        Invoke-MariaSql $bin $rootCnf "DROP DATABASE IF EXISTS ``$($f.BaseName)``;" | Out-Null
        Invoke-MariaSql $bin $rootCnf "source $($f.FullName -replace '\\', '/')" | Out-Null
        Write-Ok $f.BaseName
    }
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "`nRestore complete. You can open Kodi on the TVs again." -ForegroundColor Green
Read-Host 'Press Enter to close' | Out-Null
