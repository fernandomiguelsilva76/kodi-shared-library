#Requires -Version 5.1
<#
.SYNOPSIS
  Backs up the Kodi databases (MyVideos*, MyMusic*, kodi_shared).
  Runs daily from the scheduled task; can also be run by hand.
#>
[CmdletBinding()]
param(
    [string]$Reason = 'daily',
    [int]$Keep = 30
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$Root = $script:KslRoot
$log = Join-Path $Root 'backup.log'
function Log([string]$m) { Add-Content -Path $log -Value ("{0}  {1}" -f (Get-Date -Format 's'), $m) }

try {
    $bin = Find-MariaDBBin
    if (-not $bin) { throw 'MariaDB not found' }
    $client = Get-MariaTool $bin @('mariadb.exe', 'mysql.exe')
    $dump   = Get-MariaTool $bin @('mariadb-dump.exe', 'mysqldump.exe')
    $cnf = Join-Path $Root 'backup.cnf'

    $dbs = & $client "--defaults-extra-file=$cnf" '--batch' '--skip-column-names' '-e' 'SHOW DATABASES'
    if ($LASTEXITCODE -ne 0) { throw "Could not list databases: $dbs" }
    $dbs = @($dbs | Where-Object { $_ -match '^(MyVideos\d+|MyMusic\d+|kodi_shared)$' })

    $safeReason = $Reason -replace '[^A-Za-z0-9-]', '-'
    $dir = Join-Path $Root ("backups\{0}-{1}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $safeReason)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    foreach ($db in $dbs) {
        $out = Join-Path $dir "$db.sql"
        $msg = & $dump "--defaults-extra-file=$cnf" '--single-transaction' '--routines' '--triggers' `
            '--default-character-set=utf8mb4' "--result-file=$out" '--databases' $db 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Backup of $db failed: $msg" }
    }

    $zip = "$dir.zip"
    Compress-Archive -Path (Join-Path $dir '*') -DestinationPath $zip -Force
    Remove-Item $dir -Recurse -Force
    Log "OK $([IO.Path]::GetFileName($zip)) ($($dbs -join ', '))"
    Write-Host "Backup: $zip"

    # Keep only the latest $Keep (copies taken before a restore are never removed automatically).
    Get-ChildItem (Join-Path $Root 'backups') -Filter '*.zip' |
        Where-Object { $_.Name -notmatch 'before-restore' } |
        Sort-Object Name -Descending | Select-Object -Skip $Keep |
        ForEach-Object { Remove-Item $_.FullName -Force; Log "Removed old backup $($_.Name)" }

    # Trim the history (older than a year).
    & $client "--defaults-extra-file=$(Join-Path $Root 'root.cnf')" '-e' `
        'DELETE FROM kodi_shared.delete_log WHERE ts < NOW() - INTERVAL 365 DAY; DELETE FROM kodi_shared.activity WHERE ts < NOW() - INTERVAL 365 DAY' 2>&1 | Out-Null
    exit 0
}
catch {
    Log "ERROR $($_.Exception.Message)"
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
