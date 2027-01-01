#Requires -Version 5.1
<#
.SYNOPSIS
  Opens the Kodi Shared Library dashboard in the browser (this PC only).

.DESCRIPTION
  Serves a page on http://localhost:<port>/ (loopback only), with the library, the TVs, the library
  updates, the safeguards and the backups, including restore. Every action needs a per-session token,
  so other web pages cannot trigger anything. Stops after an hour without use, or with the Stop button.
  -ReadOnlyServer is the always-on phone version (scheduled task, port 8790): the home network can open
  it with a PIN, and it only shows information (no actions). It exits when phone access is off.
  -AlwaysOn is the copy started with Windows (scheduled task at logon): it never stops when idle and opens no
  browser; the Start menu shortcut then just opens the page.
  -Demo serves made-up data (for development; needs no MariaDB and no admin rights).
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [switch]$ReadOnlyServer,
    [switch]$AlwaysOn,
    [switch]$Demo,
    [switch]$NoBrowser
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$Root = $script:KslRoot
$BackupDir = Join-Path $Root 'backups'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$Token = [guid]::NewGuid().ToString('N')
$IdleMinutes = 60
$AppVersion = 'dev'
$versionFile = Join-Path $PSScriptRoot 'version.txt'
if (Test-Path $versionFile) { $AppVersion = (Get-Content $versionFile -Raw).Trim() }
if (-not $Port) { $Port = if ($ReadOnlyServer) { 8790 } else { 8791 } }

# dashboard.log (in the admin-only folder): start, stop and why, unexpected errors. Kept under about 1 MB.
function Write-DashLog([string]$Message) {
    if ($Demo) { return }
    try {
        $f = Join-Path $script:KslRoot 'dashboard.log'
        if ((Test-Path $f) -and (Get-Item $f).Length -gt 1MB) { Move-Item $f "$f.old" -Force }
        Add-Content $f ("{0}  {1}  {2}" -f (Get-Date -Format 's'), $(if ($ReadOnlyServer) { 'phone' } elseif ($AlwaysOn) { 'PC (always on)' } else { 'PC' }), $Message)
    } catch { }
}

# The dashboard runs without a window: show start-up problems in a message box (the phone server only logs).
function Stop-WithError([string]$Message) {
    Write-Host $Message -ForegroundColor Red
    Write-DashLog $Message
    if (-not $ReadOnlyServer -and -not $AlwaysOn) {
        try { Add-Type -AssemblyName PresentationFramework; [System.Windows.MessageBox]::Show($Message, 'Kodi Shared Library', 'OK', 'Error') | Out-Null } catch { }
    }
    exit 1
}

if (-not $Demo) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { Stop-WithError 'The dashboard needs administrator rights. Open it from the Start menu: Kodi Shared Library Dashboard.' }
    $bin = Find-MariaDBBin
    if (-not $bin) { Stop-WithError 'MariaDB was not found on this PC. Run KodiSharedLibrary-Setup again.' }
    $cnf = Join-Path $Root 'root.cnf'
}

# ---------------------------------------------------------------- data helpers
function Q([string]$Sql) { Invoke-MariaQuery $bin $cnf $Sql }

function Rows([string]$Sql, [string[]]$Cols) {
    $out = @()
    foreach ($r in (Q $Sql)) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $Cols.Count; $i++) {
            $v = if ($i -lt $r.Count) { $r[$i] } else { $null }
            if ($v -eq 'NULL') { $v = $null }
            $o[$Cols[$i]] = $v
        }
        $out += [pscustomobject]$o
    }
    return ,$out
}

. (Join-Path $PSScriptRoot 'DashboardFeatures.ps1')
. (Join-Path $PSScriptRoot 'LibraryMedia.ps1')
. (Join-Path $PSScriptRoot 'LibraryMatch.ps1')
. (Join-Path $PSScriptRoot 'ManualDownloads.ps1')

function Get-VideoDb {
    $names = @(foreach ($r in (Q "SHOW DATABASES LIKE 'myvideos%'")) { $r[0] })
    if (-not $names) { return $null }
    return ($names | Sort-Object { [int]($_ -replace '\D', '') } | Select-Object -Last 1)
}

function Get-BackupFiles {
    $list = @()
    foreach ($z in @(Get-ChildItem $BackupDir -Filter '*.zip' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        $created = $null; $reason = ''
        if ($z.BaseName -match '^(\d{8})-(\d{6})-(.+)$') {
            $created = [datetime]::ParseExact($Matches[1] + $Matches[2], 'yyyyMMddHHmmss', $null).ToString('yyyy-MM-dd HH:mm')
            $reason = $Matches[3]
        }
        $list += [pscustomobject]@{ name = $z.Name; created = $created; reason = $reason; size = $z.Length }
    }
    return ,$list
}

function Get-Clients {
    $cols = @('name', 'ip', 'kodi_version', 'db_name', 'addon_version', 'last_seen', 'mins')
    $sql = "SELECT name, IFNULL(ip, ''), kodi_version, IFNULL(db_name, ''), addon_version, " +
           "DATE_FORMAT(last_seen, '%Y-%m-%d %H:%i'), TIMESTAMPDIFF(MINUTE, last_seen, NOW())"
    if (Q "SHOW COLUMNS FROM kodi_shared.clients LIKE 'now_playing'") {
        # what the TV is playing, only if it reported it in the last 3 minutes
        $sql += ", IF(np_updated > NOW() - INTERVAL 180 SECOND, IFNULL(now_playing, ''), ''), IFNULL(np_position, 0), " +
                "IFNULL(np_total, 0), IFNULL(np_paused, 0), IFNULL(TIMESTAMPDIFF(SECOND, np_updated, NOW()), 0)"
        $cols += @('np_title', 'np_position', 'np_total', 'np_paused', 'np_age')
        if (Q "SHOW COLUMNS FROM kodi_shared.clients LIKE 'addon_status'") {
            # What the add-on last reported about itself (setup 1.5.39 / add-on 1.5.39), and how long ago.
            $sql += ", IFNULL(c.addon_status, ''), IFNULL(TIMESTAMPDIFF(MINUTE, c.status_at, NOW()), '')"
            $cols += @('addon_status', 'status_mins')
        }
        # The title in the library ("movie:12" / "tvshow:3"), found from what the TV sent: "Title (Year)" for a
        # movie, "Show S01E02 - Title" for an episode (its show). Matched in SQL, so no title text is passed in.
        $db = Get-VideoDb
        if ($db) {
            $sql += ", IFNULL((SELECT CONCAT('movie:', m.idMovie) FROM $db.movie m WHERE c.now_playing <> '' AND " +
                    "CONCAT_WS(' ', m.c00, CONCAT('(', NULLIF(LEFT(m.premiered, 4), ''), ')')) = c.now_playing LIMIT 1), " +
                    "IFNULL((SELECT CONCAT('tvshow:', t.idShow) FROM $db.tvshow t WHERE c.now_playing <> '' AND IFNULL(t.c00, '') <> '' AND " +
                    "c.now_playing LIKE CONCAT(REPLACE(REPLACE(t.c00, '%', '\%'), '_', '\_'), ' S%') ORDER BY LENGTH(t.c00) DESC LIMIT 1), ''))"
            $cols += 'np_open'
        }
    }
    $rows = Rows "$sql FROM kodi_shared.clients c ORDER BY name" $cols
    # Poster and fanart of what each TV is playing, for "Watching now" and the TV list.
    foreach ($r in $rows) {
        $r | Add-Member -NotePropertyName np_poster -NotePropertyValue '' -Force
        $r | Add-Member -NotePropertyName np_fanart -NotePropertyValue '' -Force
        if ($r.PSObject.Properties['np_open'] -and $r.np_title -and "$($r.np_open)" -match '^(movie|tvshow):(\d+)$') {
            try {
                foreach ($a in (Q "SELECT type, url FROM $db.art WHERE media_id = $($Matches[2]) AND media_type = '$($Matches[1])' AND type IN ('poster', 'fanart')")) {
                    if ($a[0] -eq 'poster' -and -not $r.np_poster) { $r.np_poster = Convert-ArtUrl $a[1] 'w154' }
                    if ($a[0] -eq 'fanart' -and -not $r.np_fanart) { $r.np_fanart = Convert-ArtUrl $a[1] 'w1280' }
                }
            } catch { }
        }
    }
    return ,$rows
}

function Get-Overview {
    $db = Get-VideoDb
    $library = $null
    if ($db) {
        $r = (Q ("SELECT (SELECT COUNT(*) FROM $db.movie), (SELECT COUNT(*) FROM $db.tvshow), " +
                 "(SELECT COUNT(*) FROM $db.episode), (SELECT COUNT(*) FROM $db.movie_view WHERE playCount > 0), " +
                 "(SELECT COUNT(*) FROM $db.episode_view WHERE playCount > 0)"))[0]
        $library = [ordered]@{ db = $db; movies = [int]$r[0]; tvshows = [int]$r[1]; episodes = [int]$r[2];
                               watched_movies = [int]$r[3]; watched_episodes = [int]$r[4] }
    }
    $settings = @{}
    foreach ($r in (Q "SELECT k, v FROM kodi_shared.backup_settings")) { $settings[$r[0]] = $r[1] }
    $meta = @{}
    foreach ($r in (Q "SELECT k, v, IFNULL(TIMESTAMPDIFF(MINUTE, CAST(v AS DATETIME), NOW()), '') FROM kodi_shared.meta")) {
        $meta[$r[0]] = @{ v = $r[1]; mins = $r[2] }
    }
    # Up next never stops the page: on an error (an older MariaDB, for one) the card just stays hidden.
    $upNext = @()
    try { $upNext = Get-UpNext $db } catch { Write-DashLog "up next failed: $($_.Exception.Message)" }
    $ov = (Q "SELECT IFNULL(DATE_FORMAT(allow_until, '%Y-%m-%d %H:%i'), ''), IF(allow_until > NOW(), 1, 0), IFNULL(set_by, '') FROM kodi_shared.guard_override WHERE id = 1")
    return [ordered]@{
        server   = [ordered]@{ computer = $env:COMPUTERNAME; now = (Get-Date -Format 'yyyy-MM-dd HH:mm'); demo = $false; version = $AppVersion }
        library  = $library
        in_progress = Get-InProgress $db
        up_next  = $upNext
        clients  = Get-Clients
        tasks    = Rows ("SELECT t.task, IFNULL(t.last_by, ''), IFNULL(t.last_result, ''), " +
                         "IF(t.lease_until > NOW() AND IFNULL(c.last_seen > NOW() - INTERVAL 12 MINUTE, 0), 1, 0), " +
                         "IF(t.lease_until > NOW() AND NOT IFNULL(c.last_seen > NOW() - INTERVAL 12 MINUTE, 0), 1, 0), " +
                         "TIMESTAMPDIFF(MINUTE, t.last_finished, NOW()) FROM kodi_shared.tasks t " +
                         "LEFT JOIN kodi_shared.clients c ON c.device_id = t.lease_owner ORDER BY t.task DESC") @('task', 'last_by', 'last_result', 'running', 'interrupted', 'mins')
        sources  = Rows "SELECT path, name FROM kodi_shared.sources ORDER BY name" @('path', 'name')
        guard    = [ordered]@{
            limits  = Rows "SELECT tbl, max_deletes, window_min FROM kodi_shared.guard_config ORDER BY tbl" @('tbl', 'max', 'window')
            allow_until = if ($ov) { $ov[0][0] } else { '' }
            allowed = if ($ov) { $ov[0][1] -eq '1' } else { $false }
            blocked_30d = [int](Q "SELECT COUNT(*) FROM kodi_shared.delete_log WHERE blocked = 1 AND ts > NOW() - INTERVAL 30 DAY")[0][0]
            recent  = Get-RecentRemovals
        }
        backups  = [ordered]@{
            settings = [ordered]@{ enabled = ($settings['enabled'] -ne '0'); time = $settings['time']; keep = [int]$settings['keep'] }
            agent_mins = $meta['agent_seen'].mins
            last_result = $meta['last_backup_result'].v
            copies = Get-BackupFiles
        }
    }
}

# The latest removals, with the poster the title had (from the PC's copy, see Update-ArtCache).
function Get-RecentRemovals {
    $poster = 'NULL'
    try {
        # The copy is refreshed at most every 10 minutes here (the agent also does it every 15).
        if (-not $script:ArtCacheAt -or ((Get-Date) - $script:ArtCacheAt).TotalMinutes -ge 10) { $script:ArtCacheAt = Get-Date; Update-ArtCache }
        $poster = Get-ArtCacheSql "TRIM(SUBSTRING_INDEX(d.info, ' | ', -1))" 'd.tbl'
    } catch { }
    $rows = Rows ("SELECT DATE_FORMAT(d.ts, '%Y-%m-%d %H:%i'), d.tbl, IFNULL(d.info, ''), IFNULL(d.client_host, ''), d.blocked, IFNULL($poster, '') " +
                  "FROM kodi_shared.delete_log d WHERE d.tbl IN ('movie', 'tvshow', 'episode', 'musicvideo') " +
                  "ORDER BY d.id DESC LIMIT 20") @('ts', 'tbl', 'info', 'client', 'blocked', 'poster')
    foreach ($r in $rows) { $r.poster = Convert-ArtUrl $r.poster 'w92' }
    Add-TvNames $rows
    return ,$rows
}

function Get-Titles([string]$Kind) {
    $db = Get-VideoDb
    if (-not $db) { return ,@() }
    if ($Kind -eq 'movies') {
        $rows = Rows ("SELECT v.c00, IFNULL(LEFT(v.premiered, 4), ''), IFNULL(v.playCount, 0), LEFT(IFNULL(v.dateAdded, ''), 10), " +
                      "IFNULL(ROUND(v.resumeTimeInSeconds), 0), IFNULL(ROUND(v.totalTimeInSeconds), 0), v.idMovie, IFNULL(a.url, ''), IFNULL(r.rating, ''), " +
                      "IFNULL(LEFT(v.lastPlayed, 10), '') " +
                      "FROM $db.movie_view v LEFT JOIN $db.art a ON a.media_id = v.idMovie AND a.media_type = 'movie' AND a.type = 'poster' " +
                      "LEFT JOIN $db.rating r ON r.rating_id = v.c05 ORDER BY v.c00") @('title', 'year', 'playcount', 'added', 'resume', 'total', 'id', 'poster', 'rating', 'last')
    } else {
        $rows = Rows ("SELECT v.c00, IFNULL(v.totalCount, 0), IFNULL(v.watchedcount, 0), IFNULL(v.totalSeasons, 0), LEFT(IFNULL(v.dateAdded, ''), 10), " +
                      "v.idShow, IFNULL(a.url, ''), IFNULL(r.rating, ''), IFNULL(LEFT(v.c05, 4), ''), IFNULL(LEFT(v.lastPlayed, 10), '') FROM $db.tvshow_view v " +
                      "LEFT JOIN $db.art a ON a.media_id = v.idShow AND a.media_type = 'tvshow' AND a.type = 'poster' " +
                      "LEFT JOIN $db.rating r ON r.rating_id = v.c04 ORDER BY v.c00") @('title', 'episodes', 'watched', 'seasons', 'added', 'id', 'poster', 'rating', 'year', 'last')
    }
    foreach ($r in $rows) {
        $r.poster = Convert-ArtUrl $r.poster 'w185'
        $v = ConvertTo-Num $r.rating; $r.rating = $(if ($v) { [math]::Round($v, 1) } else { $null })
    }
    return ,$rows
}

$HistoryKinds = @{
    added   = "'added'"
    removed = "'removed', 'blocked'"
    watched = "'watched', 'unwatched'"
    system  = "'update', 'clean', 'backup', 'restore', 'guard', 'tv', 'setting', 'cleanup', 'ratings', 'trailer', 'match'"
}

function Get-History([string]$Group, [string]$Search) {
    $hasActivity = [bool](Q "SHOW TABLES FROM kodi_shared LIKE 'activity'")
    $union = "SELECT ts, IF(blocked = 1, 'blocked', 'removed') AS kind, info AS item, tbl AS detail, client_host AS client " +
             "FROM kodi_shared.delete_log WHERE tbl IN ('movie', 'tvshow', 'episode', 'musicvideo')"
    if ($hasActivity) { $union += " UNION ALL SELECT ts, kind, item, detail, client FROM kodi_shared.activity" }
    # Posters only for library events (added, removed, watched...): the title as the PC's copy knows it.
    $poster = 'NULL'
    try { $poster = Get-ArtCacheSql "TRIM(SUBSTRING_INDEX(h.item, ' | ', -1))" 'h.detail' } catch { }
    $sql = "SELECT DATE_FORMAT(ts, '%Y-%m-%d %H:%i'), kind, IFNULL(item, ''), IFNULL(detail, ''), IFNULL(client, ''), " +
           "TIMESTAMPDIFF(MINUTE, ts, NOW()), IF(h.kind IN ('added', 'removed', 'blocked', 'watched', 'unwatched'), IFNULL($poster, ''), '') " +
           "FROM ($union) h WHERE 1 = 1"
    if ($HistoryKinds.ContainsKey($Group)) { $sql += " AND kind IN ($($HistoryKinds[$Group]))" }
    if ($Search) { $sql += " AND item LIKE '%$((ConvertTo-SqlText $Search 80) -replace '[%_]', '')%'" }
    $sql += " ORDER BY h.ts DESC LIMIT 500"
    $rows = Rows $sql @('ts', 'kind', 'item', 'detail', 'client', 'mins', 'poster')
    foreach ($r in $rows) { $r.poster = Convert-ArtUrl $r.poster 'w92' }
    Add-TvNames $rows
    return ,$rows
}

function Get-DemoHistory {
    $e = @(
        @('2026-11-28 21:40', 'watched', 'Reacher S03E01 - Persona Non Grata', 'episode', 'kodi@192.168.1.212', '8'),
        @('2026-11-28 21:31', 'update', 'Library update on KODI SALA', 'automatic', 'kodi@192.168.1.216', '17'),
        @('2026-11-28 21:31', 'added', 'Project Hail Mary (2026)', 'movie', 'kodi@192.168.1.216', '17'),
        @('2026-11-28 21:02', 'removed', 'ksl-guard-v2 | Primetime (2026)', 'movie', 'kodi@192.168.1.216', '46'),
        @('2026-11-28 20:30', 'backup', 'Backup made (manual)', '', 'PC', '78'),
        @('2026-11-28 19:42', 'removed', 'ksl-guard-v1', 'tvshow', 'kodi@192.168.1.216', '186'),
        @('2026-11-27 23:40', 'blocked', 'ksl-guard-v2 | Shelter (2026)', 'movie', 'kodi@192.168.1.212', '1308'),
        @('2026-11-27 23:39', 'guard', 'Mass removal permission cancelled', 'on KODI PAIS', 'kodi@192.168.1.212', '1309'),
        @('2026-11-27 20:05', 'tv', 'KODI PAIS joined the shared library', 'Kodi 21.2', 'kodi@192.168.1.212', '1495'))
    return @($e | ForEach-Object { [pscustomobject]@{ ts = $_[0]; kind = $_[1]; item = $_[2]; detail = $_[3]; client = $_[4]; mins = $_[5] } })
}

function Get-InProgress([string]$Db) {
    if (-not $Db) { return ,@() }
    $rows = Rows ("SELECT kind, item, resume, total, last, open_id, IFNULL((SELECT url FROM $Db.art a WHERE a.media_id = p.open_id " +
        "AND a.media_type = IF(p.kind = 'movie', 'movie', 'tvshow') AND a.type = 'poster' LIMIT 1), '') FROM (" +
        "SELECT 'movie' AS kind, CONCAT_WS(' ', c00, CONCAT('(', NULLIF(LEFT(premiered, 4), ''), ')')) AS item, " +
        "ROUND(resumeTimeInSeconds) AS resume, ROUND(totalTimeInSeconds) AS total, IFNULL(lastPlayed, '') AS last, idMovie AS open_id " +
        "FROM $Db.movie_view WHERE resumeTimeInSeconds > 0 " +
        "UNION ALL SELECT 'episode', CONCAT(strTitle, ' S', LPAD(c12, 2, '0'), 'E', LPAD(c13, 2, '0'), " +
        "IF(IFNULL(c00, '') = '', '', CONCAT(' - ', c00))), ROUND(resumeTimeInSeconds), ROUND(totalTimeInSeconds), " +
        "IFNULL(lastPlayed, ''), idShow FROM $Db.episode_view WHERE resumeTimeInSeconds > 0) p " +
        "ORDER BY last DESC LIMIT 20") @('kind', 'item', 'resume', 'total', 'last', 'id', 'poster')
    foreach ($r in $rows) { $r.poster = Convert-ArtUrl $r.poster 'w185' }
    return ,$rows
}

# Up next: the next episode in the library of each TV show watched in the last 60 days, after the last episode
# watched. That episode comes from the history (kodi_shared.activity), since watched episodes are often deleted at
# once. Shows whose next episode is already part-way are left out (they are in "Continue watching").
function Get-UpNextSql([string]$Db) {
    $code = "REGEXP_SUBSTR(item, ' S[0-9]+E[0-9]+')"
    $show = "REGEXP_REPLACE(item, ' S[0-9]+E[0-9]+( - .*)?`$', '')"
    $num = 'CAST(IFNULL(NULLIF({0}, ''''), ''0'') AS UNSIGNED)'
    $s = $num -f 'e.c12'; $e = $num -f 'e.c13'
    $after = "e.idShow = t.idShow AND IFNULL(e.playCount, 0) = 0 AND ($s > w.s OR ($s = w.s AND $e > w.e))"
    return ("SELECT t.c00, t.idShow, LPAD(x.c12, 2, '0'), LPAD(x.c13, 2, '0'), IFNULL(x.c00, ''), w.last, " +
        "(SELECT COUNT(*) FROM $Db.episode_view e WHERE $after), " +
        "IFNULL((SELECT a.url FROM $Db.art a WHERE a.media_id = t.idShow AND a.media_type = 'tvshow' AND a.type = 'poster' LIMIT 1), '') " +
        "FROM (SELECT shw, s, e, last FROM (SELECT $show AS shw, CAST(SUBSTRING($code, 3) AS UNSIGNED) AS s, " +
        "CAST(SUBSTRING_INDEX($code, 'E', -1) AS UNSIGNED) AS e, DATE_FORMAT(ts, '%Y-%m-%d %H:%i') AS last, " +
        "ROW_NUMBER() OVER (PARTITION BY $show ORDER BY ts DESC) AS rn FROM kodi_shared.activity " +
        "WHERE kind = 'watched' AND detail = 'episode' AND ts > NOW() - INTERVAL 60 DAY AND item REGEXP ' S[0-9]+E[0-9]+') h WHERE rn = 1) w " +
        "JOIN $Db.tvshow t ON t.c00 = w.shw " +
        "JOIN $Db.episode_view x ON x.idEpisode = (SELECT e.idEpisode FROM $Db.episode_view e WHERE $after ORDER BY $s, $e LIMIT 1) " +
        "WHERE IFNULL(x.resumeTimeInSeconds, 0) = 0 ORDER BY w.last DESC LIMIT 12")
}

function Get-UpNext([string]$Db) {
    if (-not $Db -or -not (Q "SHOW TABLES FROM kodi_shared LIKE 'activity'")) { return ,@() }
    $rows = Rows (Get-UpNextSql $Db) @('show', 'id', 'season', 'episode', 'title', 'last', 'left', 'poster')
    foreach ($r in $rows) { $r.poster = Convert-ArtUrl $r.poster 'w185' }
    return ,$rows
}

function Invoke-Script([string]$Name, [string[]]$ScriptArgs) {
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root $Name) @ScriptArgs 2>&1
    return @{ ok = ($LASTEXITCODE -eq 0); output = (($out | ForEach-Object { "$_" }) -join "`n") }
}

function Assert-BackupName([string]$Name) {
    if ($Name -notmatch '^[A-Za-z0-9._-]+\.zip$' -or -not (Test-Path (Join-Path $BackupDir $Name) -PathType Leaf)) {
        throw 'Unknown backup'
    }
}

# ---------------------------------------------------------------- demo data
function Get-DemoOverview {
    $copies = @()
    for ($i = 0; $i -lt 6; $i++) {
        $d = (Get-Date).Date.AddDays(-$i).AddHours(4)
        $copies += [pscustomobject]@{ name = $d.ToString('yyyyMMdd-HHmmss') + '-daily.zip'; created = $d.ToString('yyyy-MM-dd HH:mm');
                                      reason = 'daily'; size = 1572864 + $i * 4096 }
    }
    return [ordered]@{
        server  = [ordered]@{ computer = 'HOME-PC'; now = (Get-Date -Format 'yyyy-MM-dd HH:mm'); demo = $true; version = $AppVersion }
        library = [ordered]@{ db = 'myvideos131'; movies = 18; tvshows = 22; episodes = 41; watched_movies = 7; watched_episodes = 19 }
        in_progress = @([pscustomobject]@{ kind = 'movie'; item = 'You Can See Everything (2026)'; resume = '2310'; total = '6120'; last = '2026-11-29 21:05:00'; id = '8'; poster = '/logo.png' },
                        [pscustomobject]@{ kind = 'episode'; item = 'Reacher S03E02 - Truckin'; resume = '1500'; total = '2880'; last = '2026-11-28 22:40:00'; id = '4'; poster = $null })
        up_next = @([pscustomobject]@{ show = 'Dark Matter (2024)'; id = '2'; season = '01'; episode = '05'; title = 'Behind the Door'; last = '2026-11-29 22:10'; left = '5'; poster = '/logo.png' },
                    [pscustomobject]@{ show = 'The Bear'; id = '5'; season = '04'; episode = '03'; title = 'Scallop'; last = '2026-11-26 21:30'; left = '8'; poster = $null })
        clients = @([pscustomobject]@{ name = 'KODI SALA'; ip = '192.168.1.216'; kodi_version = '21.2'; db_name = 'myvideos131'; addon_version = '1.3.6'; last_seen = (Get-Date -Format 'yyyy-MM-dd HH:mm'); mins = '2'
                                       np_title = 'You Can See Everything (2026)'; np_position = '3190'; np_total = '6120'; np_paused = '0'; np_age = '20'; np_open = 'movie:3'; np_poster = '/logo.png'; np_fanart = ''; addon_status = 'OK | Network: OK, read 11.8 MB/s, needs 3.4 MB/s, buffer 256 MB auto, checked 2026-12-10 21:12 | helper last looked 21:40:12'; status_mins = '1' },
                    [pscustomobject]@{ name = 'KODI PAIS'; ip = '192.168.1.212'; kodi_version = '21.2'; db_name = 'myvideos131'; addon_version = '1.3.0'; last_seen = '2026-11-28 18:10'; mins = '190'; addon_status = "Problems: new titles: ValueError('example'); network too slow for the heaviest films (read 2.6 MB/s, they need 3.4 MB/s) | Network: too slow, read 2.6 MB/s, needs 3.4 MB/s, buffer 256 MB auto, checked 2026-12-10 18:02 | helper last looked 18:09:58"; status_mins = '190' })
        tasks   = @([pscustomobject]@{ task = 'scan'; last_by = 'KODI PAIS'; last_result = 'ok'; running = '0'; interrupted = '1'; mins = '12' },
                    [pscustomobject]@{ task = 'clean'; last_by = 'KODI PAIS'; last_result = 'ok'; running = '0'; mins = '600' })
        sources = @([pscustomobject]@{ path = 'nfs://192.168.1.159/g/MEDIA/MOVIES/'; name = 'MOVIES' },
                    [pscustomobject]@{ path = 'nfs://192.168.1.159/g/MEDIA/SERIES/'; name = 'SERIES' })
        guard   = [ordered]@{
            limits = @([pscustomobject]@{ tbl = 'episode'; max = '200'; window = '30' }, [pscustomobject]@{ tbl = 'files'; max = '250'; window = '30' },
                       [pscustomobject]@{ tbl = 'movie'; max = '10'; window = '30' }, [pscustomobject]@{ tbl = 'tvshow'; max = '5'; window = '30' })
            allow_until = ''; allowed = $false; blocked_30d = 1
            recent = @([pscustomobject]@{ ts = '2026-11-28 21:02'; tbl = 'movie'; info = 'ksl-guard-v1 | Primetime'; client = 'kodi@192.168.1.216'; blocked = '0' },
                       [pscustomobject]@{ ts = '2026-11-27 23:40'; tbl = 'movie'; info = 'ksl-guard-v1 | Shelter'; client = 'kodi@192.168.1.212'; blocked = '1' })
        }
        backups = [ordered]@{ settings = [ordered]@{ enabled = $true; time = '04:00'; keep = 30 }; agent_mins = '4';
                              last_result = 'OK (daily)'; copies = $copies }
    }
}

function Get-DemoTitles([string]$Kind) {
    if ($Kind -eq 'movies') {
        return @('Breeder|2026|0|0', 'Caught Stealing|2025|1|0', 'Crime 101|2026|0|0', 'Mickey 17|2025|1|0', 'Project Hail Mary|2026|0|0',
                 'The Martian|2015|2|0', 'Tuner|2026|0|0', 'Whalefall|2026|0|0', 'You Can See Everything|2026|0|2310') | ForEach-Object {
            $script:demoId++
            $p = $_ -split '\|'; [pscustomobject]@{ title = $p[0]; year = $p[1]; playcount = $p[2]; added = $(if ($p[0] -eq 'Whalefall') { (Get-Date).AddDays(-1).ToString('yyyy-MM-dd') } else { '2026-11-{0:00}' -f ($script:demoId % 28 + 1) }); resume = $p[3]; total = '6120'
                                                    last = $(if ($p[2] -ne '0') { '2026-10-{0:00}' -f ($script:demoId % 28 + 1) } else { '' }); id = $script:demoId; poster = $(if ($script:demoId % 3) { '/logo.png' } else { $null }); rating = [math]::Round(5.8 + ($script:demoId * 0.37) % 2.6, 1) } }
    }
    return @('Black Doves|12|12|2', 'Dark Matter (2024)|9|4|1', 'House of the Dragon|18|18|2', 'Reacher|24|10|3', 'The Bear|38|38|4') | ForEach-Object {
        $script:demoId++
        $p = $_ -split '\|'; [pscustomobject]@{ title = $p[0]; episodes = $p[1]; watched = $p[2]; seasons = $p[3]; added = '2026-11-{0:00}' -f ($script:demoId % 28 + 1)
                                                id = $script:demoId; poster = '/logo.png'; rating = [math]::Round(6.9 + ($script:demoId * 0.53) % 2, 1)
                                                year = [string](2016 + $script:demoId % 9); last = '2026-11-{0:00}' -f ($script:demoId % 27 + 1) } }
}

# ---------------------------------------------------------------- HTTP
function Send($Ctx, [int]$Code, $Body, [string]$Type = 'application/json; charset=utf-8', [string]$Cache = 'no-store') {
    if ($Body -is [byte[]]) { $bytes = $Body }
    else {
        if ($Type -like 'application/json*') { $Body = ConvertTo-Json -InputObject $Body -Depth 6 -Compress }
        $bytes = [Text.Encoding]::UTF8.GetBytes([string]$Body)
    }
    $Ctx.Response.StatusCode = $Code
    $Ctx.Response.ContentType = $Type
    $Ctx.Response.Headers['Cache-Control'] = $Cache
    $Ctx.Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Ctx.Response.ContentLength64 = $bytes.Length
    $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Ctx.Response.OutputStream.Close()
}

function Read-Json($Ctx) {
    $reader = New-Object IO.StreamReader($Ctx.Request.InputStream, [Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    if (-not $text) { return [pscustomobject]@{} }
    return ($text | ConvertFrom-Json)
}

function Invoke-Action([string]$Path, $Body) {
    if ($Demo -and $Path -in '/api/match/apply', '/api/match/undo') { return @{ ok = $true; request = 1; message = 'Demo: a TV would now read the show again.' } }
    if ($Demo) { Start-Sleep -Milliseconds 600; return @{ ok = $true; message = "Demo: '$Path' would run now." } }
    switch ($Path) {
        '/api/backup-now' {
            $keep = [int](Q "SELECT v FROM kodi_shared.backup_settings WHERE k = 'keep'")[0][0]
            $r = Invoke-Script 'Backup-KodiDatabase.ps1' @('-Reason', 'manual', '-Keep', "$keep")
            Invoke-Script 'Sync-KodiBackups.ps1' @() | Out-Null
            Add-Activity $bin $cnf 'backup' $(if ($r.ok) { 'Backup made (manual, PC dashboard)' } else { 'Backup FAILED (manual, PC dashboard)' })
            return @{ ok = $r.ok; message = $(if ($r.ok) { 'Backup made.' } else { "Backup failed: $($r.output)" }) }
        }
        '/api/settings' {
            $enabled = if ($Body.enabled) { '1' } else { '0' }
            if ($Body.time -notmatch '^([01]\d|2[0-3]):[0-5]\d$') { throw 'Invalid time' }
            $keep = [int]$Body.keep
            if ($keep -lt 1 -or $keep -gt 365) { throw 'Invalid number of copies' }
            Q "UPDATE kodi_shared.backup_settings SET v = '$enabled' WHERE k = 'enabled'" | Out-Null
            Q "UPDATE kodi_shared.backup_settings SET v = '$($Body.time)' WHERE k = 'time'" | Out-Null
            Q "UPDATE kodi_shared.backup_settings SET v = '$keep' WHERE k = 'keep'" | Out-Null
            Invoke-Script 'Sync-KodiBackups.ps1' @() | Out-Null
            Add-Activity $bin $cnf 'setting' $(if ($enabled -eq '1') { "Daily backup at $($Body.time), keeping $keep copies" } else { "Daily backup off, keeping $keep copies" }) 'PC dashboard'
            return @{ ok = $true; message = 'Backup settings saved.' }
        }
        '/api/delete-backup' {
            Assert-BackupName $Body.name
            if ((Get-BackupFiles).Count -le 1) { throw 'Refused: it is the only backup left' }
            Remove-Item (Join-Path $BackupDir $Body.name) -Force
            Add-Content (Join-Path $Root 'agent.log') ("{0}  deleted {1} (PC dashboard)" -f (Get-Date -Format 's'), $Body.name)
            Add-Activity $bin $cnf 'backup' "Backup deleted: $($Body.name)" 'PC dashboard'
            Invoke-Script 'Sync-KodiBackups.ps1' @() | Out-Null
            return @{ ok = $true; message = "Deleted $($Body.name)." }
        }
        '/api/restore' {
            Assert-BackupName $Body.name
            if ($Body.confirm -cne 'RESTORE') { throw 'Type RESTORE to confirm' }
            $r = Invoke-Script 'Restore-KodiDatabase.ps1' @('-Name', $Body.name, '-Yes')
            Invoke-Script 'Sync-KodiBackups.ps1' @() | Out-Null
            return @{ ok = $r.ok; message = $(if ($r.ok) { 'Restored. You can open Kodi on the TVs again.' } else { "Restore failed: $($r.output)" }) }
        }
        '/api/allow' {
            $min = [int]$Body.minutes
            if ($min -lt 0 -or $min -gt 60) { throw 'Invalid minutes' }
            Q "CALL kodi_shared.allow_mass_delete($min, 'PC dashboard')" | Out-Null
            Add-Activity $bin $cnf 'guard' $(if ($min) { "Mass removal allowed for $min minutes" } else { 'Mass removal permission cancelled' }) 'PC dashboard'
            return @{ ok = $true; message = $(if ($min) { "Mass removal allowed for $min minutes." } else { 'Guard restored.' }) }
        }
        '/api/cleanup/remove' {
            $days = [int]$Body.days
            if ($days -lt 0 -or $days -gt 3650) { throw 'Invalid number of days' }
            $keys = @($Body.keys | Where-Object { $_ -match '^(movie|tvshow):\d+$' })
            if (-not $keys) { throw 'Nothing selected' }
            return @{ ok = $true; message = (Remove-CleanupItems $keys $days ([bool]$Body.unmonitor)) }
        }
        '/api/manual/add' { return @{ ok = $true; message = (Add-ManualDownload $Body) } }
        '/api/manual/mkdir' { return @{ ok = $true; message = 'Folder made.'; path = (New-ManualFolder ([string]$Body.path) ([string]$Body.name)) } }
        '/api/manual/folder' { return @{ ok = $true; message = (Set-ManualFolder ([string]$Body.path)) } }
        '/api/manual/remove' { return @{ ok = $true; message = (Remove-ManualDownload ([string]$Body.id)) } }
        '/api/arr/save' { return @{ ok = $true; message = (Save-ArrConfig $Body.service $Body.url $Body.key ([bool]$Body.disconnect)) } }
        '/api/phone/save' { return @{ ok = $true; message = (Set-PhoneAccess ([bool]$Body.enabled) ([string]$Body.pin)) } }
        '/api/tv/address' { return @{ ok = $true; message = (Set-AddressTv @($Body.items)) } }
        '/api/tmdb/save' { return @{ ok = $true; message = (Save-TmdbConfig ([string]$Body.key) ([bool]$Body.disconnect) $Body.auto) } }
        '/api/ratings/main' { return @{ ok = $true; message = (Save-MainRating ([string]$Body.main)) } }
        '/api/update/install' { return @{ ok = $true; message = (Install-Update) } }
        '/api/ratings/refresh' { return @{ ok = $true; message = (Update-Ratings 'PC dashboard') } }
        '/api/match/apply' { return (Set-ShowMatch ([int]$Body.id) ([string]$Body.tmdb) ([string]$Body.group) @($Body.files) ($Body.sonarr -ne $false)) }
        '/api/match/undo' { return (Undo-ShowMatch ([int]$Body.id)) }
        '/api/trailer/set' { return @{ ok = $true; message = (Set-TitleTrailer $(if ($Body.kind) { [string]$Body.kind } else { 'movie' }) ([int]$Body.id) ([string]$Body.key)) } }
        default { throw "Unknown action $Path" }
    }
}

# Settings shown on the page (never the API keys or the PIN).
function Get-PublicConfig {
    $cfg = Get-DashConfig
    return [ordered]@{
        shares = @(Get-Shares)
        radarr = [ordered]@{ url = "$($cfg.radarr.url)"; has_key = [bool]$cfg.radarr.key }
        sonarr = [ordered]@{ url = "$($cfg.sonarr.url)"; has_key = [bool]$cfg.sonarr.key }
        phone  = Get-PhoneStatus
        tmdb   = [ordered]@{ has_key = [bool]$cfg.tmdb.key }
        ratings = Get-RatingsStatus $cfg
    }
}

function Get-RatingsStatus($Cfg) {
    $meta = @{}
    foreach ($r in (Q "SELECT k, v FROM kodi_shared.meta WHERE k IN ('ratings_at', 'ratings_result')")) { $meta[$r[0]] = $r[1] }
    $main = if ($script:MainRatingChoices -contains "$($Cfg.ratings.main)") { "$($Cfg.ratings.main)" } else { 'imdb' }
    return [ordered]@{ auto = ($Cfg.ratings.auto -ne $false); main = $main; last_at = "$($meta['ratings_at'])"; last_result = "$($meta['ratings_result'])"
                       ready = [bool](($Cfg.radarr.url -and $Cfg.radarr.key) -or $Cfg.tmdb.key) }
}

# ---------------------------------------------------------------- phone sessions (read-only server)
$Sessions = @{}          # token -> expiry
$Failures = @{}          # ip -> @(count, first failure time)
function Test-Session($Req) {
    $c = $Req.Cookies['ksl_session']
    if (-not $c -or -not $Sessions.ContainsKey($c.Value)) { return $false }
    if ($Sessions[$c.Value] -lt (Get-Date)) { $Sessions.Remove($c.Value); return $false }
    return $true
}

function Test-Pin([string]$Ip, [string]$Pin) {
    $f = $Failures[$Ip]
    if ($f -and $f[0] -ge 5 -and ((Get-Date) - $f[1]).TotalMinutes -lt 15) { throw 'Too many wrong PINs. Try again in 15 minutes.' }
    $p = (Get-DashConfig).phone
    if ($p.pin_hash -and $Pin -match '^\d{4,8}$' -and (Get-PinHash $Pin $p.pin_salt) -eq $p.pin_hash) { $Failures.Remove($Ip); return $true }
    if (-not $f -or ((Get-Date) - $f[1]).TotalMinutes -ge 15) { $f = @(0, (Get-Date)) }
    $Failures[$Ip] = @(($f[0] + 1), $f[1])
    return $false
}

$LoginPage = @'
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kodi Shared Library</title><link rel="icon" href="/logo.png"><style>
:root{--bg:#f5f7fa;--s:#fff;--ink:#0f172a;--m:#64748b;--l:#e3e8ef;--b:#2f55b4;--bad:#b91c1c}
@media(prefers-color-scheme:dark){:root{--bg:#0d1117;--s:#161b24;--ink:#e6ebf3;--m:#8b97ab;--l:#263042;--b:#7b9cff;--bad:#f87171}}
*{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;background:var(--bg);color:var(--ink);font:15px/1.5 "Segoe UI",system-ui,sans-serif;padding:16px}
form{background:var(--s);border:1px solid var(--l);border-radius:14px;padding:28px;width:min(360px,100%);text-align:center}
img{width:64px;height:64px;border-radius:12px}h1{font-size:18px;margin:12px 0 4px}p{color:var(--m);margin:0 0 18px;font-size:13px}
input{width:100%;height:48px;font-size:24px;letter-spacing:.4em;text-align:center;border:1px solid var(--l);border-radius:10px;background:var(--bg);color:var(--ink)}
button{margin-top:14px;width:100%;height:44px;border:0;border-radius:10px;background:var(--b);color:#fff;font-weight:600;font-size:15px}
.e{color:var(--bad);margin-top:12px;font-size:13px;min-height:1em}</style></head><body>
<form method="post" action="/login"><img src="/logo.png" alt=""><h1>Kodi Shared Library</h1><p>Read-only view. Enter the PIN set on the PC.</p>
<input name="pin" type="password" inputmode="numeric" pattern="[0-9]*" maxlength="8" autocomplete="current-password" autofocus aria-label="PIN">
<button type="submit">Open</button><div class="e">__ERROR__</div></form></body></html>
'@

if ($ReadOnlyServer -and -not $Demo -and -not (Get-DashConfig).phone.enabled) { Write-Host 'Phone access is off.'; exit 0 }

$html = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'dashboard.html'), [Text.Encoding]::UTF8)
$page = $html.Replace('__TOKEN__', $(if ($ReadOnlyServer) { '' } else { $Token })).Replace('__READONLY__', $(if ($ReadOnlyServer) { 'true' } else { 'false' })).Replace('__ALWAYSON__', $(if ($AlwaysOn) { 'true' } else { 'false' })).Replace('__APPVERSION__', $AppVersion)
$logoPath = Join-Path $PSScriptRoot 'logo.png'
# Run from the repository (demo / development): the add-on's copy of the logo.
if (-not (Test-Path $logoPath)) { $logoPath = Join-Path $PSScriptRoot '..\addon\service.sharedlibrary\resources\logo.png' }
$logo = $null   # assigned directly: an if-expression would unroll the byte[] into object[]
if (Test-Path $logoPath) { $logo = [IO.File]::ReadAllBytes($logoPath) }

$listener = New-Object Net.HttpListener
# The phone server listens on the network (runs as SYSTEM); in demo mode it stays on localhost.
$listener.Prefixes.Add($(if ($ReadOnlyServer -and -not $Demo) { "http://+:$Port/" } else { "http://localhost:$Port/" }))
try { $listener.Start() }
catch {
    # Already running (the Start menu shortcut was used again): just open it.
    if (-not $ReadOnlyServer -and -not $NoBrowser -and -not $AlwaysOn) {
        try { Invoke-WebRequest "http://localhost:$Port/" -UseBasicParsing -TimeoutSec 3 | Out-Null; Start-Process "http://localhost:$Port/"; exit 0 } catch { }
    }
    Stop-WithError "The dashboard could not start on port ${Port}: $($_.Exception.Message)"
}
$url = "http://localhost:$Port/"
Write-Host "Kodi Shared Library dashboard: $url  $(if ($ReadOnlyServer) { '(read-only, phone)' } else { '(press Stop on the page to end)' })"
if (-not $NoBrowser -and -not $ReadOnlyServer -and -not $AlwaysOn) { Start-Process $url }

function Send-Redirect($Ctx, [string]$To, [string]$Cookie) {
    if ($Cookie) { $Ctx.Response.Headers.Add('Set-Cookie', $Cookie) }
    $Ctx.Response.StatusCode = 303
    $Ctx.Response.RedirectLocation = $To
    $Ctx.Response.Close()
}

# ---------------------------------------------------------------- new version of the app
# Reads the releases of the public GitHub repository (a plain GET, nothing is sent), at most every 30 min.
function Test-NewerVersion([string]$Latest, [string]$Current) {
    $a = $Latest.TrimStart('v') -as [version]; $b = $Current.TrimStart('v') -as [version]
    return [bool]($a -and $b -and $a -gt $b)
}

# One entry per published release: version, date, notes (one line each), whether its installer is there yet.
function ConvertFrom-GitHubReleases($Releases) {
    $list = @()
    foreach ($r in @($Releases)) {
        if (-not $r -or $r.draft -or $r.prerelease) { continue }
        $ver = "$($r.tag_name)".TrimStart('v')
        if ($ver -notmatch '^\d+\.\d+\.\d+$') { continue }
        $file = "KodiSharedLibrary-Setup-$ver.exe"
        $pub = $r.published_at
        $pub = if ($pub -is [datetime]) { $pub.ToString('yyyy-MM-dd') } elseif ("$pub".Length -ge 10) { "$pub".Substring(0, 10) } else { '' }
        $list += [pscustomobject]@{ version = $ver; published = $pub
            notes = @("$($r.body)" -split "`r?`n" | ForEach-Object { $_.Trim() -replace '^[-*]\s+', '' } | Where-Object { $_ } | Select-Object -First 12)
            file = $(if (@($r.assets) | Where-Object { $_.name -eq $file }) { $file } else { '' }) }
    }
    return ,@($list | Sort-Object { [version]$_.version } -Descending)
}

function Select-SetupReleases($Releases) {
    return ,@($Releases | Where-Object { $_.file })
}

# What changed in every version newer than the installed one (newest first, at most 15 versions).
function Get-ChangesSince($Releases, [string]$Current) {
    $out = @($Releases | Where-Object { Test-NewerVersion $_.version $Current } | Select-Object -First 15 |
             ForEach-Object { [ordered]@{ version = $_.version; published = $_.published; notes = @($_.notes) } })
    return ,$out
}

function Get-UpdateInfo([switch]$Force) {
    $repo = 'fernandomiguelsilva76/kodi-shared-library'
    if (-not $script:UpdateCache) { $script:UpdateCache = @{ at = [datetime]::MinValue; ttl = 0; data = $null; ok = $false; checked = '' } }
    $c = $script:UpdateCache
    if ($Force -or ((Get-Date) - $c.at).TotalSeconds -ge $c.ttl) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            # All recent releases, so the notes of every version since the installed one can be shown.
            $all = Invoke-RestMethod "https://api.github.com/repos/$repo/releases?per_page=30" -TimeoutSec 6 `
                     -Headers @{ 'User-Agent' = 'KodiSharedLibrary'; Accept = 'application/vnd.github+json' }
            # Only releases with a PC setup: a version that changes only the add-on reaches the TVs through the Kodi
            # repository and has nothing to install here.
            $rel = Select-SetupReleases (ConvertFrom-GitHubReleases $all)
            if (-not $rel.Count) { throw 'no published release with a PC setup found' }
            $top = $rel[0]
            $c.data = @{ latest = $top.version; notes = $top.notes; published = $top.published; releases = $rel
                         page = "https://github.com/$repo/releases/tag/v$($top.version)"; file = $top.file }
            # A release whose notes are not there yet is checked again soon, so its notes are not missed for 30 min.
            $c.ok = $true; $c.ttl = $(if (@($top.notes).Count) { 1800 } else { 120 })
        } catch {
            $c.ok = $false; $c.ttl = 600
            try { Write-DashLog "new version check failed: $($_.Exception.GetBaseException().Message)" } catch { }
        }
        $c.at = Get-Date; $c.checked = Get-Date -Format 'yyyy-MM-dd HH:mm'
    }
    $d = $c.data
    $available = [bool]($d -and (Test-NewerVersion $d.latest $AppVersion))
    return [ordered]@{ current = $AppVersion; ok = $c.ok; checked = $c.checked; available = $available
                       latest = $(if ($d) { $d.latest } else { '' }); published = $(if ($d) { $d.published } else { '' })
                       notes = @($(if ($d) { $d.notes }))
                       changes = $(if ($available) { Get-ChangesSince $d.releases $AppVersion } else { ,@() }); page = $(if ($d) { $d.page } else { "https://github.com/$repo/releases" })
                       file = $(if ($available) { $d.file } else { '' }) }
}

# Windows only lets the program the user is using bring a window to the front; a window opened by a process in
# the background (this dashboard) only flashes in the taskbar. Pressing and releasing Alt first lifts that lock.
function Show-WindowInFront([string]$ProcessName, [int]$Seconds = 20) {
    try {
        if (-not ('Ksl.Win' -as [type])) {
            Add-Type -Namespace Ksl -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
'@
        }
        $until = (Get-Date).AddSeconds($Seconds)
        while ((Get-Date) -lt $until) {
            foreach ($p in (Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
                $h = $p.MainWindowHandle
                if ($h -eq [IntPtr]::Zero -or -not $p.MainWindowTitle) { continue }
                if ([Ksl.Win]::IsIconic($h)) { [Ksl.Win]::ShowWindow($h, 9) | Out-Null }   # SW_RESTORE
                [Ksl.Win]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)                      # Alt down
                [Ksl.Win]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)                      # Alt up
                [Ksl.Win]::SetForegroundWindow($h) | Out-Null
                if ([Ksl.Win]::GetForegroundWindow() -eq $h) { return $true }
            }
            Start-Sleep -Milliseconds 300
        }
    } catch { }
    return $false
}

# Downloads the installer of the new version from the project's GitHub releases and opens it on this PC.
function Install-Update {
    $u = Get-UpdateInfo -Force
    if (-not $u.ok) { throw 'Could not reach GitHub to check for a new version. Try again later.' }
    if (-not $u.available) { throw "There is no new version: v$AppVersion is the latest." }
    if (-not $u.file) { throw "Version $($u.latest) has no installer yet (it is still being built). Try again in a few minutes." }
    $dir = Join-Path $env:TEMP 'KodiSharedLibrary-update'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $dest = Join-Path $dir $u.file
    $url = "https://github.com/fernandomiguelsilva76/kodi-shared-library/releases/download/v$($u.latest)/$($u.file)"
    $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'   # the progress bar makes 5.1 downloads very slow
    try { Invoke-WebRequest $url -OutFile $dest -UseBasicParsing -TimeoutSec 300 -Headers @{ 'User-Agent' = 'KodiSharedLibrary' } }
    finally { $ProgressPreference = $old }
    if ((Get-Item $dest).Length -lt 500KB) { Remove-Item $dest -Force; throw 'The download is incomplete. Try again.' }
    Write-DashLog "installing version $($u.latest)"
    Start-Process $dest
    # The installer's wizard runs in a "KodiSharedLibrary-Setup-x.y.z.tmp" process; put it in front of the browser.
    if (-not (Show-WindowInFront 'KodiSharedLibrary-Setup*')) { Write-DashLog 'could not bring the installer to the front' }
    return "Version $($u.latest) downloaded. The installer is open on this PC: follow it. Settings, library and backups are kept; this page stops while it installs and comes back by itself."
}

# Lists are returned with the comma operator: PowerShell unrolls a function's output, so without it an
# empty list became "nothing" (answered 404) and a one-item list became a plain object (the page broke).
$NotFound = '__ksl_not_found__'
function Get-Data([string]$Path, $Req) {
    $q = $Req.QueryString
    switch ($Path) {
        '/api/ping' { return @{ ok = $true; version = $AppVersion } }
        '/api/update' {
            if ($ReadOnlyServer) { return $NotFound }
            if ($Demo) {
                return [ordered]@{ current = $AppVersion; ok = $true; checked = (Get-Date -Format 'yyyy-MM-dd HH:mm'); available = $true; latest = '9.9.9'
                                   published = (Get-Date -Format 'yyyy-MM-dd'); notes = @('Demo: what changes in the new version shows here.')
                                   changes = @([ordered]@{ version = '9.9.9'; published = (Get-Date -Format 'yyyy-MM-dd'); notes = @('Demo: what changes in the new version shows here.') },
                                               [ordered]@{ version = '9.9.8'; published = (Get-Date -Format 'yyyy-MM-dd'); notes = @('Demo: and what changed in the versions in between.', 'One line per change.') })
                                   page = 'https://github.com/fernandomiguelsilva76/kodi-shared-library/releases'; file = 'KodiSharedLibrary-Setup-9.9.9.exe' }
            }
            return Get-UpdateInfo -Force:($q['force'] -eq '1')
        }
        '/api/overview' { return $(if ($Demo) { Get-DemoOverview } else { Get-Overview }) }
        '/api/movies'   { return ,@($(if ($Demo) { Get-DemoTitles 'movies' } else { Get-Titles 'movies' })) }
        '/api/tvshows'  { return ,@($(if ($Demo) { Get-DemoTitles 'tvshows' } else { Get-Titles 'tvshows' })) }
        '/api/history'  { return ,@($(if ($Demo) { Get-DemoHistory } else { Get-History $q['group'] $q['q'] })) }
        '/api/stats'    { return $(if ($Demo) { Get-DemoStats } else { Get-Stats }) }
        '/api/arr'      { return $(if ($Demo) { Get-DemoArr } else { Get-ArrOverview }) }
        '/api/manual'   { return $(if ($Demo) { Get-DemoManualDownloads } else { Get-ManualDownloads }) }
        '/api/manual/dirs' {
            if ($ReadOnlyServer) { throw 'Read-only view' }
            return $(if ($Demo) { Get-DemoManualFolders ([string]$q['path']) } else { Get-ManualFolders ([string]$q['path']) })
        }
        '/api/manual/lookup' {
            if ($ReadOnlyServer) { throw 'Read-only view' }
            $k = if ($q['kind'] -eq 'movie') { 'movie' } else { 'series' }
            return ,@($(if ($Demo) { Find-DemoManualTarget $k $q['q'] } else { Find-ManualTarget $k ([string]$q['q']) }))
        }
        '/api/arr/history' {
            $d = [int]$q['days']; if ($d -lt 1 -or $d -gt 365) { $d = 30 }
            return $(if ($Demo) { Get-DemoArrHistory $d } else { Get-ArrHistory $d })
        }
        '/api/cleanup'  {
            $d = [int]$q['days']; if ($d -lt 0 -or $d -gt 3650) { $d = 90 }
            return ,@($(if ($Demo) { Get-DemoCleanup } else { Get-CleanupCandidates $d }) |
                      Select-Object key, kind, title, last, days, size, exists, where)
        }
        '/api/health'   { return $(if ($Demo) { Get-DemoHealth } else { Get-Health }) }
        '/api/title'    {
            $kind = $q['kind']; $id = 0
            if ($kind -notin @('movie', 'tvshow') -or -not [int]::TryParse("$($q['id'])", [ref]$id) -or $id -le 0) { return $NotFound }
            return $(if ($Demo) { Get-DemoDetail $kind $id } else { Get-TitleDetail $kind $id })
        }
        '/api/trailers' {
            $kind = $(if ($q['kind']) { $q['kind'] } else { 'movie' }); $id = 0
            if ($ReadOnlyServer -or $kind -notin @('movie', 'tvshow') -or -not [int]::TryParse("$($q['id'])", [ref]$id) -or $id -le 0) { return $NotFound }
            if ($q['from'] -eq 'youtube') { return $(if ($Demo) { Get-DemoTrailerSearch } else { Find-YouTubeTrailers $kind $id }) }
            return $(if ($Demo) { Get-DemoTrailers } else { Get-TrailerOptions $kind $id })
        }
        # Fix match (TV shows): what the library has, the search, the episode orders, and how a request is going.
        '/api/match' {
            $id = 0
            if ($ReadOnlyServer -or -not [int]::TryParse("$($q['id'])", [ref]$id) -or $id -le 0) { return $NotFound }
            return $(if ($Demo) { Get-DemoMatchInfo $id } else { Get-MatchInfo $id })
        }
        '/api/match/search' {
            if ($ReadOnlyServer) { return $NotFound }
            return ,@($(if ($Demo) { Find-DemoMatchSeries ([string]$q['q']) } else { Find-MatchSeries ([string]$q['q']) }))
        }
        '/api/match/orders' {
            $id = 0
            if ($ReadOnlyServer -or -not [int]::TryParse("$($q['id'])", [ref]$id) -or $id -le 0) { return $NotFound }
            return $(if ($Demo) { Get-DemoMatchOrders ([string]$q['tmdb']) } else { Get-MatchOrders $id ([string]$q['tmdb']) })
        }
        '/api/match/unmatched' {
            if ($ReadOnlyServer) { return $NotFound }
            return ,@($(if ($Demo) { [pscustomobject]@{ id = '2'; title = 'One Hundred Years of Solitude'; files = @('One Hundred Years of Solitude - S01E16 - WEBDL-1080p.mkv') } } else { Get-UnmatchedEpisodes }))
        }
        '/api/match/status' {
            $id = 0
            if ($ReadOnlyServer -or -not [int]::TryParse("$($q['request'])", [ref]$id) -or $id -le 0) { return $NotFound }
            if ($Demo) { return [ordered]@{ id = $id; status = 'done'; result = '7 episodes in the library.'; by = 'KODI SALA'; new_id = '2'; mins = 0 } }
            $r = Get-LastMatchRequest "id = $id"
            return $(if ($r) { $r } else { $NotFound })
        }
        '/api/art'      {
            if ($Demo) { return $NotFound }
            $file = Resolve-ArtFile "$($q['p'])"
            if (-not $file) { return $NotFound }
            return @{ __file = $file }
        }
        '/api/config'   {
            if ($ReadOnlyServer) { return $NotFound }
            if ($Demo) {
                return [ordered]@{ shares = @('G:\MEDIA'); radarr = @{ url = 'http://localhost:7878'; has_key = $true }
                                   sonarr = @{ url = ''; has_key = $false }
                                   phone = @{ enabled = $true; has_pin = $true; urls = @('http://192.168.1.159:8790/'); running = $true; installed = $true }
                                   tmdb = @{ has_key = $false }
                                   ratings = @{ auto = $true; ready = $true; last_at = '2026-11-29 04:15:00'; last_result = 'Ratings refreshed from Radarr: 14 movie(s) updated.' } }
            }
            return Get-PublicConfig
        }
    }
    return $NotFound
}

function Send-Data($Ctx, $Data) {
    if ($Data -is [string] -and $Data -eq $NotFound) { Send $Ctx 404 @{ error = 'Not found' }; return }
    if ($Data -is [hashtable] -and $Data.ContainsKey('__file')) {
        Send $Ctx 200 ([IO.File]::ReadAllBytes($Data.__file)) (Get-ArtContentType $Data.__file) 'private, max-age=86400'; return
    }
    Send $Ctx 200 $Data
}

$lastUse = Get-Date
$stopReason = 'listener closed'; $failsInRow = 0
Write-DashLog "started (version $AppVersion, port $Port)"
try {
    while ($listener.IsListening) {
        $pending = $listener.GetContextAsync()
        while (-not $pending.AsyncWaitHandle.WaitOne(1000)) {
            # The page pings while it is open (also in a background tab), so this only happens after it was closed.
            if (-not $ReadOnlyServer -and -not $AlwaysOn -and ((Get-Date) - $lastUse).TotalMinutes -gt $IdleMinutes) {
                $stopReason = "no page open for $IdleMinutes minutes"; Write-Host 'Idle for an hour: stopping.'; $listener.Stop(); break
            }
        }
        if (-not $listener.IsListening) { break }
        # A request that failed before it arrived (connection dropped, network change) must not end the server.
        try { $ctx = $pending.Result; $failsInRow = 0 }
        catch {
            Write-DashLog "request failed: $($_.Exception.GetBaseException().Message)"
            if (++$failsInRow -ge 20) { $stopReason = 'too many failed requests in a row'; break }
            Start-Sleep -Milliseconds 500; continue
        }
        $lastUse = Get-Date
        $req = $ctx.Request
        $path = $req.Url.AbsolutePath
        try {
            if ($path -eq '/logo.png') { if ($null -ne $logo) { Send $ctx 200 $logo 'image/png' } else { Send $ctx 404 @{ error = 'no logo' } }; continue }

            if ($ReadOnlyServer) {
                # ---- phone: PIN login, then read-only
                if (-not $Demo -and -not (Get-DashConfig).phone.enabled) { $stopReason = 'phone access turned off'; Send $ctx 503 'Phone access is off.' 'text/plain'; $listener.Stop(); break }
                $ip = $req.RemoteEndPoint.Address.ToString()
                if ($path -eq '/login' -and $req.HttpMethod -eq 'POST') {
                    $form = (New-Object IO.StreamReader($req.InputStream)).ReadToEnd()
                    $pin = if ($form -match '(?:^|&)pin=([^&]*)') { [uri]::UnescapeDataString($Matches[1]) } else { '' }
                    try { $okPin = $Demo -or (Test-Pin $ip $pin) }
                    catch { Send $ctx 429 $LoginPage.Replace('__ERROR__', $_.Exception.Message) 'text/html; charset=utf-8'; continue }
                    if (-not $okPin) { Send $ctx 401 $LoginPage.Replace('__ERROR__', 'Wrong PIN.') 'text/html; charset=utf-8'; continue }
                    $t = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
                    $Sessions[$t] = (Get-Date).AddDays(30)
                    Send-Redirect $ctx '/' "ksl_session=$t; Path=/; Max-Age=2592000; HttpOnly; SameSite=Strict"
                    continue
                }
                if ($path -eq '/logout') { Send-Redirect $ctx '/' 'ksl_session=; Path=/; Max-Age=0'; continue }
                if (-not (Test-Session $req)) {
                    if ($path -eq '/') { Send $ctx 200 $LoginPage.Replace('__ERROR__', '') 'text/html; charset=utf-8' } else { Send $ctx 401 @{ error = 'Sign in' } }
                    continue
                }
                if ($req.HttpMethod -ne 'GET') { Send $ctx 403 @{ ok = $false; message = 'Read-only view: use the dashboard on the PC.' }; continue }
                if ($path -eq '/') { Send $ctx 200 $page 'text/html; charset=utf-8'; continue }
                Send-Data $ctx (Get-Data $path $req)
                continue
            }

            # ---- full dashboard on this PC
            if ($req.Url.Host -notin @('localhost', '127.0.0.1')) { Send $ctx 403 @{ error = 'Forbidden' }; continue }
            if ($req.HttpMethod -eq 'GET') {
                if ($path -eq '/') { Send $ctx 200 $page 'text/html; charset=utf-8'; continue }
                Send-Data $ctx (Get-Data $path $req)
            } elseif ($req.HttpMethod -eq 'POST') {
                if ($req.Headers['X-Token'] -ne $Token) { Send $ctx 403 @{ error = 'Forbidden' }; continue }
                if ($path -eq '/api/stop') { $stopReason = 'Stop button'; Send $ctx 200 @{ ok = $true; message = 'Dashboard stopped.' }; $listener.Stop(); break }
                Send $ctx 200 (Invoke-Action $path (Read-Json $ctx))
            } else {
                Send $ctx 405 @{ error = 'Method not allowed' }
            }
        } catch {
            try { Send $ctx 200 @{ ok = $false; message = $_.Exception.Message } } catch { }
        }
    }
} catch {
    $stopReason = "crashed: $($_.Exception.GetBaseException().Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    throw
} finally {
    Write-DashLog "stopped: $stopReason"
    if ($listener.IsListening) { $listener.Stop() }
    $listener.Close()
}
