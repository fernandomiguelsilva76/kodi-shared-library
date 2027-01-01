#Requires -Version 5.1
<#
.SYNOPSIS
  PC agent for the backups managed from the TVs. Runs every 15 minutes (and at startup) as SYSTEM.

.DESCRIPTION
  - Carries out requests the TVs left in kodi_shared.backup_requests ("back up now", "delete this copy").
  - Makes the daily backup at the time set from the TVs (or as soon as the PC is on, if it was off then).
  - Keeps only the number of copies set from the TVs.
  - Publishes the list of copies (kodi_shared.backups) and its own heartbeat, so the TVs can show them.
  - Records in the history the additions the TV add-on before 1.5.7 missed.
  - Makes the rating Kodi shows the IMDb one (or the one chosen in the PC dashboard).
  - Once a week, refreshes the ratings in the library from Radarr / TMDB (if connected in the PC dashboard).
  - Puts back the trailers chosen on a TV or in the PC dashboard if a library refresh replaced them (and writes
    them to the title's .nfo); shares the TMDB key with the TVs.
  - Replaces the trailers Kodi's scraper chose that do not play in this country (never one the user chose).
  Everything a TV sends is validated here; restoring is only possible on the PC.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$Root = $script:KslRoot
$BackupDir = Join-Path $Root 'backups'
$log = Join-Path $Root 'agent.log'
function Log([string]$m) { Add-Content -Path $log -Value ("{0}  {1}" -f (Get-Date -Format 's'), $m) }

$bin = Find-MariaDBBin
$cnf = Join-Path $Root 'root.cnf'
function Q([string]$Sql) { Invoke-MariaQuery $bin $cnf $Sql }
function SetMeta([string]$k, [string]$v) {
    Q "INSERT INTO kodi_shared.meta (k, v) VALUES ('$k', '$(ConvertTo-SqlText $v)') ON DUPLICATE KEY UPDATE v = VALUES(v)" | Out-Null
}
function Rows([string]$Sql, [string[]]$Cols) {
    $out = @()
    foreach ($r in (Q $Sql)) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $Cols.Count; $i++) { $v = if ($i -lt $r.Count) { $r[$i] } else { $null }; if ($v -eq 'NULL') { $v = $null }; $o[$Cols[$i]] = $v }
        $out += [pscustomobject]$o
    }
    return ,$out
}
function Get-VideoDb {
    $names = @(foreach ($r in (Q "SHOW DATABASES LIKE 'myvideos%'")) { $r[0] })
    if (-not $names) { return $null }
    return ($names | Sort-Object { [int]($_ -replace '\D', '') } | Select-Object -Last 1)
}
# Only needed for the weekly ratings refresh: backups must keep working even if they are missing.
foreach ($extra in 'DashboardFeatures.ps1', 'LibraryMedia.ps1', 'ManualDownloads.ps1') {
    $extraPath = Join-Path $PSScriptRoot $extra
    if (Test-Path $extraPath) { . $extraPath }
}

function Get-Zips { @(Get-ChildItem $BackupDir -Filter '*.zip' -ErrorAction SilentlyContinue | Sort-Object Name -Descending) }

function Invoke-Backup([string]$Reason, [int]$Keep) {
    $script = Join-Path $PSScriptRoot 'Backup-KodiDatabase.ps1'
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -Reason $Reason -Keep $Keep 2>&1
    $ok = ($LASTEXITCODE -eq 0)
    $msg = if ($ok) { "OK ($Reason)" } else { "FAILED ($Reason): $(($out | Select-Object -Last 1))" }
    SetMeta 'last_backup_at' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    SetMeta 'last_backup_result' $msg
    Log "backup $msg"
    Add-Activity $bin $cnf 'backup' $(if ($ok) { "Backup made ($Reason)" } else { "Backup FAILED ($Reason)" }) ''
    if (-not $ok) { throw $msg }
    return $msg
}

try {
    if (-not $bin) { throw 'MariaDB not found' }
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'backup_requests'")) { throw 'Schema too old: run the setup 1.3.0 or newer' }
    SetMeta 'agent_seen' (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')

    # Settings from the TVs, validated.
    $s = @{}
    foreach ($r in (Q "SELECT k, v FROM kodi_shared.backup_settings")) { $s[$r[0]] = $r[1] }
    $keep = 30
    if ($s['keep'] -match '^\d{1,3}$' -and [int]$s['keep'] -ge 1 -and [int]$s['keep'] -le 365) { $keep = [int]$s['keep'] }
    $time = if ($s['time'] -match '^([01]\d|2[0-3]):[0-5]\d$') { $s['time'] } else { '04:00' }
    $enabled = ($s['enabled'] -ne '0')

    # Requests from the TVs (several "back up now" in a row are done once).
    $didBackup = $false
    foreach ($r in (Q "SELECT id, action, IFNULL(target, ''), IFNULL(requested_by, '') FROM kodi_shared.backup_requests WHERE status = 'pending' ORDER BY id")) {
        $id = [int]$r[0]; $action = $r[1]; $target = $r[2]; $by = $r[3]
        Q "UPDATE kodi_shared.backup_requests SET status = 'running' WHERE id = $id" | Out-Null
        try {
            switch ($action) {
                'backup' {
                    if ($didBackup) { $res = 'Done together with the previous request' }
                    else { $res = Invoke-Backup 'manual' $keep; $didBackup = $true }
                }
                'delete' {
                    if ($target -notmatch '^[A-Za-z0-9._-]+\.zip$') { throw 'Invalid backup name' }
                    $path = Join-Path $BackupDir $target
                    if (-not (Test-Path $path -PathType Leaf)) { throw 'Backup not found' }
                    if ((Get-Zips).Count -le 1) { throw 'Refused: it is the only backup left' }
                    Remove-Item $path -Force
                    $res = "Deleted $target"
                    Log "deleted $target (asked by $by)"
                    Add-Activity $bin $cnf 'backup' "Backup deleted: $target" "asked by $by"
                }
                default { throw "Unknown request '$action'" }
            }
            Q "UPDATE kodi_shared.backup_requests SET status = 'done', result = '$(ConvertTo-SqlText $res)', done_at = NOW() WHERE id = $id" | Out-Null
        } catch {
            $err = $_.Exception.Message
            Q "UPDATE kodi_shared.backup_requests SET status = 'failed', result = '$(ConvertTo-SqlText $err)', done_at = NOW() WHERE id = $id" | Out-Null
            Log "request $id ($action) failed: $err"
        }
    }

    # Daily backup: at the set time, or as soon as the PC is on if it was off then.
    if ($enabled) {
        $today = Get-Date -Format 'yyyyMMdd'
        $due = (Get-Date).Date.Add([TimeSpan]::Parse($time))
        $doneToday = Get-Zips | Where-Object { $_.Name -like "$today-*-daily.zip" }
        if ((Get-Date) -ge $due -and -not $doneToday) {
            try { Invoke-Backup 'daily' $keep | Out-Null } catch { }
        }
    }

    # Additions the older TV add-ons did not record in the history.
    try { $n = Repair-AddedHistory; if ($n) { Log "history: $n missing addition(s) recorded" } }
    catch { Log "history repair failed: $($_.Exception.Message)" }

    # Trailers chosen on a TV or in the PC dashboard: put them back if a library refresh replaced them, keep the
    # .nfo in step, and share the TMDB key with the TVs.
    try { Publish-TmdbKey; $n = Restore-ChosenTrailers 'movie'; if ($n) { Log "chosen trailer put back on $n movie(s)" } }
    catch { Log "trailer check failed: $($_.Exception.Message)" }
    try { $n = Restore-ChosenTrailers 'tvshow'; if ($n) { Log "chosen trailer put back on $n TV show(s)" } }
    catch { Log "TV show trailer check failed: $($_.Exception.Message)" }

    # Trailers Kodi's scraper chose that do not play in this country: replaced by one that does.
    foreach ($kind in 'movie', 'tvshow') {
        try { if (Get-Command Update-BlockedTrailers -ErrorAction SilentlyContinue) { $n = Update-BlockedTrailers $kind; if ($n) { Log "blocked trailer replaced on $n $kind(s)" } } }
        catch { Log "blocked trailers check failed ($kind): $($_.Exception.Message)" }
    }

    # The slow query log, if it was still on from the diagnostics (setup 1.5.37 to 1.5.41): back to how it was.
    try { if (Get-Command Update-SlowLog -ErrorAction SilentlyContinue) { Update-SlowLog | Out-Null } }
    catch { Log "slow query log check failed: $($_.Exception.Message)" }

    # Free space of the library's disks, for the forecast in the dashboard's Statistics.
    try { if (Get-Command Save-DiskSnapshot -ErrorAction SilentlyContinue) { Save-DiskSnapshot | Out-Null } }
    catch { Log "disk space check failed: $($_.Exception.Message)" }

    # Downloads added by hand in the dashboard: imported when finished even with the dashboard page closed.
    try { if (Get-Command Get-ManualDownloads -ErrorAction SilentlyContinue) { Get-ManualDownloads | Out-Null } }
    catch { Log "downloads added by hand: $($_.Exception.Message)" }

    # Which TV has each address, so the history keeps the TV's name after its address changes.
    try { if (Get-Command Update-ClientAddresses -ErrorAction SilentlyContinue) { Update-ClientAddresses } }
    catch { Log "TV addresses: $($_.Exception.Message)" }

    # Posters of the library's titles, kept so removed titles still show theirs in the dashboard.
    try { if (Get-Command Update-ArtCache -ErrorAction SilentlyContinue) { Update-ArtCache } }
    catch { Log "poster copy failed: $($_.Exception.Message)" }

    # The rating Kodi shows (IMDb by default, chosen in the PC dashboard), also on titles added since the last run.
    try { $n = Set-MainRatings; if ($n) { Log "main rating set on $n title(s)" } }
    catch { Log "main rating failed: $($_.Exception.Message)" }

    # Weekly ratings refresh (Radarr / TMDB), unless it was turned off in the PC dashboard.
    try {
        $cfg = Get-DashConfig
        $ready = ($cfg.radarr.url -and $cfg.radarr.key) -or $cfg.tmdb.key
        if ($ready -and $cfg.ratings.auto -ne $false) {
            $last = Q ("SELECT IFNULL(TIMESTAMPDIFF(HOUR, CAST(v AS DATETIME), NOW()), 999) FROM kodi_shared.meta WHERE k = 'ratings_at'")
            if (-not $last -or [int]$last[0][0] -ge 168) { Log (Update-Ratings 'weekly, PC') }
        }
    } catch {
        Log "ratings refresh failed: $($_.Exception.Message)"
        Q "INSERT INTO kodi_shared.meta (k, v) VALUES ('ratings_at', '$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')') ON DUPLICATE KEY UPDATE v = VALUES(v)" | Out-Null
        Q "INSERT INTO kodi_shared.meta (k, v) VALUES ('ratings_result', 'FAILED: $(ConvertTo-SqlText $_.Exception.Message 200)') ON DUPLICATE KEY UPDATE v = VALUES(v)" | Out-Null
    }

    # Retention also applies when the TVs lower the number of copies.
    Get-Zips | Where-Object { $_.Name -notmatch 'before-restore' } | Select-Object -Skip $keep |
        ForEach-Object { Remove-Item $_.FullName -Force; Log "removed old backup $($_.Name)"
                         Add-Activity $bin $cnf 'backup' "Old backup removed: $($_.Name)" "keeping $keep copies" }

    # Publish the list for the TVs.
    $values = @()
    foreach ($z in (Get-Zips | Select-Object -First 200)) {
        if ($z.BaseName -match '^(\d{8})-(\d{6})-(.+)$') {
            $created = [datetime]::ParseExact($Matches[1] + $Matches[2], 'yyyyMMddHHmmss', $null).ToString('yyyy-MM-dd HH:mm:ss')
            $values += "('$(ConvertTo-SqlText $z.Name 128)', '$created', $($z.Length), '$(ConvertTo-SqlText $Matches[3] 64)')"
        }
    }
    Q "DELETE FROM kodi_shared.backups" | Out-Null
    if ($values) {
        Q ("INSERT INTO kodi_shared.backups (name, created, size_bytes, reason) VALUES " + ($values -join ', ')) | Out-Null
    }
    # Keep the request history short.
    Q "DELETE FROM kodi_shared.backup_requests WHERE done_at < NOW() - INTERVAL 30 DAY" | Out-Null
    exit 0
}
catch {
    Log "ERROR $($_.Exception.Message)"
    exit 1
}
