# Dashboard features: statistics, suggested cleanup, file health, Radarr/Sonarr, phone access.
# Dot-sourced by Start-KodiDashboard.ps1 (needs Q, Rows, Get-VideoDb, $bin, $cnf from there).

$script:DashConfigFile = Join-Path $script:KslRoot 'dashboard.json'
$script:VideoExt = @('.mkv', '.mp4', '.avi', '.m4v', '.mov', '.wmv', '.ts', '.m2ts', '.mpg', '.mpeg', '.webm', '.iso')
$script:SubExt = @('.srt', '.ass', '.ssa', '.sub', '.vtt', '.idx', '.sup')
$script:PhoneTask = 'Kodi Shared Library Phone Dashboard'
$script:PhoneRule = 'Kodi Shared Library (phone dashboard)'
$script:PhonePort = 8790

# ---------------------------------------------------------------- config (admin-only folder)
function Get-DashConfig {
    if (Test-Path $script:DashConfigFile) {
        try { return (Get-Content $script:DashConfigFile -Raw | ConvertFrom-Json) } catch { }
    }
    return [pscustomobject]@{}
}

function Save-DashConfig($Config) {
    [IO.File]::WriteAllText($script:DashConfigFile, ($Config | ConvertTo-Json -Depth 6), $script:Utf8NoBom)
}

function Set-Prop($Object, [string]$Name, $Value) {
    if ($Object.PSObject.Properties[$Name]) { $Object.$Name = $Value }
    else { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

# ---------------------------------------------------------------- Kodi path -> path on this PC
function Get-Shares {
    $cfg = Get-DashConfig
    if ($cfg.shares) { return @($cfg.shares) }
    # Fallback: the folders where setup left kodi-shared-library.json.
    $found = @()
    foreach ($d in (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root -match '^[A-Z]:\\$' })) {
        foreach ($pattern in @('*\kodi-shared-library.json', '*\*\kodi-shared-library.json')) {
            Get-Item (Join-Path $d.Root $pattern) -ErrorAction SilentlyContinue | ForEach-Object { $found += $_.DirectoryName }
        }
    }
    return @($found | Select-Object -Unique)
}

# nfs://192.168.1.159/g/MEDIA/MOVIES/X/x.mkv + share G:\MEDIA  ->  G:\MEDIA\MOVIES\X\x.mkv
function ConvertTo-LocalPath([string]$KodiPath, [string[]]$Shares) {
    if (-not $KodiPath -or $KodiPath -like 'stack://*') { return $null }
    $p = [uri]::UnescapeDataString(($KodiPath -replace '^[a-zA-Z]+://[^/]*/', '/'))
    foreach ($s in $Shares) {
        $leaf = Split-Path $s -Leaf
        if (-not $leaf) { continue }
        $idx = $p.IndexOf("/$leaf/", [StringComparison]::OrdinalIgnoreCase)
        if ($idx -ge 0) {
            $rest = $p.Substring($idx + $leaf.Length + 2).TrimEnd('/')
            return $(if ($rest) { Join-Path $s ($rest -replace '/', '\') } else { $s })
        }
    }
    return $null
}

function Test-IsVideo([IO.FileInfo]$File) {
    return ($script:VideoExt -contains $File.Extension.ToLower()) -and ($File.Name -notmatch '(?i)(^|[\.\-_ ])(sample|trailer)([\.\-_ ]|$)')
}

function Get-FolderSize([string]$Path) {
    if (Test-Path $Path -PathType Container) {
        return [long](Get-ChildItem $Path -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    }
    if (Test-Path $Path -PathType Leaf) { return (Get-Item $Path).Length }
    return 0
}

# What to remove for a movie file: its own folder when it is alone there (Radarr style), otherwise the
# file plus its sidecar files (same base name: .nfo, .srt, -poster.jpg ...).
function Get-MovieTargets([string]$LocalFile, [string[]]$Shares) {
    if (-not $LocalFile -or -not (Test-Path $LocalFile -PathType Leaf)) { return @() }
    $dir = Split-Path $LocalFile -Parent
    $isRoot = [bool]($Shares | Where-Object { $dir.TrimEnd('\') -ieq $_.TrimEnd('\') })
    $videos = @(Get-ChildItem $dir -File -ErrorAction SilentlyContinue | Where-Object { Test-IsVideo $_ })
    $depth = 0
    foreach ($s in $Shares) { if ($dir.StartsWith($s, [StringComparison]::OrdinalIgnoreCase)) { $depth = ($dir.Substring($s.Length).Trim('\') -split '\\').Count } }
    if ($videos.Count -eq 1 -and -not $isRoot -and $depth -ge 2) { return @($dir) }   # e.g. MEDIA\MOVIES\Title (Year)
    $base = [IO.Path]::GetFileNameWithoutExtension($LocalFile)
    return @(Get-ChildItem $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) } |
             ForEach-Object { $_.FullName })
}

# ---------------------------------------------------------------- statistics
function Get-Stats {
    $db = Get-VideoDb
    if (-not $db) { return @{ available = $false } }
    # What was watched comes from the history (kodi_shared.activity): titles are often deleted once watched, and
    # their watched state goes with them. The library only counts for plays from before the history began.
    $act = [bool](Q "SHOW TABLES FROM kodi_shared LIKE 'activity'")
    $details = $act -and [bool](Q "SHOW COLUMNS FROM kodi_shared.activity LIKE 'genre'")
    $first = '9999-12-31'
    if ($act) {
        $r = Q "SELECT IFNULL(MIN(ts), '9999-12-31') FROM kodi_shared.activity WHERE kind = 'watched'"
        if ($r -and "$($r[0][0])" -match '^\d{4}-\d{2}-\d{2}[ \d:.]*$') { $first = "$($r[0][0])" }
    }
    $w = "kind = 'watched' AND detail IN ('movie', 'episode') AND item NOT LIKE 'plugin://%'"
    $h = (Q ("SELECT IFNULL(SUM(CAST(IFNULL(NULLIF(c11, ''), '0') AS UNSIGNED)), 0), " +
             "(SELECT IFNULL(SUM(CAST(IFNULL(NULLIF(c09, ''), '0') AS UNSIGNED)), 0) FROM $db.episode_view WHERE playCount > 0 AND lastPlayed < '$first'), " +
             $(if ($details) { "(SELECT IFNULL(SUM(runtime), 0) FROM kodi_shared.activity WHERE $w AND detail = 'movie'), " +
                               "(SELECT IFNULL(SUM(runtime), 0) FROM kodi_shared.activity WHERE $w AND detail = 'episode') " } else { "0, 0 " }) +
             "FROM $db.movie_view WHERE playCount > 0 AND lastPlayed < '$first'"))[0]
    if (-not $h) { $h = @(0, 0, 0, 0) }
    $since = "DATE_FORMAT(NOW() - INTERVAL 11 MONTH, '%Y-%m')"
    $added = Rows ("SELECT m, SUM(mv), SUM(ep) FROM (SELECT LEFT(dateAdded, 7) AS m, 1 AS mv, 0 AS ep FROM $db.movie_view " +
                   "UNION ALL SELECT LEFT(dateAdded, 7), 0, 1 FROM $db.episode_view) x WHERE m >= $since GROUP BY m ORDER BY m") @('month', 'movies', 'episodes')
    $parts = @("SELECT LEFT(lastPlayed, 7) AS m, 1 AS mv, 0 AS ep FROM $db.movie_view WHERE playCount > 0 AND lastPlayed < '$first'",
               "SELECT LEFT(lastPlayed, 7), 0, 1 FROM $db.episode_view WHERE playCount > 0 AND lastPlayed < '$first'")
    if ($act) { $parts += "SELECT LEFT(ts, 7), detail = 'movie', detail = 'episode' FROM kodi_shared.activity WHERE $w" }
    $watched = Rows ("SELECT m, SUM(mv), SUM(ep) FROM (" + ($parts -join ' UNION ALL ') + ") x " +
                     "WHERE m >= $since GROUP BY m ORDER BY m") @('month', 'movies', 'episodes')
    $byTv = @()
    if (Q "SHOW TABLES FROM kodi_shared LIKE 'activity'") {
        $byTv = Rows ("SELECT client, SUM(detail = 'movie'), SUM(detail = 'episode') FROM kodi_shared.activity " +
                      "WHERE $w AND ts > NOW() - INTERVAL 365 DAY GROUP BY client ORDER BY COUNT(*) DESC") @('client', 'movies', 'episodes')
    }
    # Genres of what was watched (each movie or episode watched counts once): from the history, which keeps them
    # for titles deleted since (setup 1.5.21 / add-on 1.5.21), plus the library's genres for older plays.
    $genres = @{}
    foreach ($r in (Q ("SELECT g.name, COUNT(*) FROM (" +
                       "SELECT gl.genre_id FROM $db.movie_view m JOIN $db.genre_link gl ON gl.media_type = 'movie' AND gl.media_id = m.idMovie " +
                       "WHERE m.playCount > 0 AND m.lastPlayed < '$first' UNION ALL " +
                       "SELECT gl.genre_id FROM $db.episode_view e JOIN $db.genre_link gl ON gl.media_type = 'tvshow' AND gl.media_id = e.idShow " +
                       "WHERE e.playCount > 0 AND e.lastPlayed < '$first') x JOIN $db.genre g ON g.genre_id = x.genre_id GROUP BY g.name"))) {
        if ($r[0]) { $genres[$r[0]] = [int]$r[1] + [int]$genres[$r[0]] }
    }
    if ($details) {
        foreach ($r in (Q "SELECT genre, COUNT(*) FROM kodi_shared.activity WHERE $w AND IFNULL(genre, '') <> '' AND ts > NOW() - INTERVAL 365 DAY GROUP BY genre")) {
            foreach ($g in ($r[0] -split '\s*/\s*')) { if ($g) { $genres[$g] = [int]$r[1] + [int]$genres[$g] } }
        }
    }
    $topGenres = @($genres.GetEnumerator() | Sort-Object @{ Expression = { $_.Value }; Descending = $true }, @{ Expression = { $_.Key } } |
                   Select-Object -First 8 | ForEach-Object { [pscustomobject]@{ genre = $_.Key; count = $_.Value } })
    # With the poster and fanart, for the banner and the list on the Statistics page (Kodi's own art addresses).
    $waiting = Rows ("SELECT v.c00, IFNULL(LEFT(v.premiered, 4), ''), LEFT(v.dateAdded, 10), DATEDIFF(NOW(), v.dateAdded), v.idMovie, " +
                     "IFNULL((SELECT a.url FROM $db.art a WHERE a.media_id = v.idMovie AND a.media_type = 'movie' AND a.type = 'poster' LIMIT 1), ''), " +
                     "IFNULL((SELECT a.url FROM $db.art a WHERE a.media_id = v.idMovie AND a.media_type = 'movie' AND a.type = 'fanart' LIMIT 1), '') " +
                     "FROM $db.movie_view v WHERE IFNULL(v.playCount, 0) = 0 AND IFNULL(v.resumeTimeInSeconds, 0) = 0 ORDER BY v.dateAdded LIMIT 10") @('title', 'year', 'added', 'days', 'id', 'poster', 'fanart')
    if (Get-Command Convert-ArtUrl -ErrorAction SilentlyContinue) {
        foreach ($r in $waiting) { $r.poster = Convert-ArtUrl $r.poster 'w154'; $r.fanart = Convert-ArtUrl $r.fanart 'w1280' }
    }
    return [ordered]@{ available = $true; movie_hours = [math]::Round(([double]$h[0] + [double]$h[2]) / 3600, 1)
                       episode_hours = [math]::Round(([double]$h[1] + [double]$h[3]) / 3600, 1)
                       added = $added; watched = $watched; by_tv = $byTv; genres = $topGenres; waiting = $waiting }
}

# ---------------------------------------------------------------- suggested cleanup
function Get-CleanupCandidates([int]$Days) {
    $db = Get-VideoDb
    if (-not $db) { return ,@() }
    $shares = Get-Shares
    $out = @()
    $movies = Rows ("SELECT idMovie, c00, IFNULL(LEFT(premiered, 4), ''), LEFT(lastPlayed, 10), DATEDIFF(NOW(), lastPlayed), strPath, strFileName " +
                    "FROM $db.movie_view WHERE playCount > 0 AND lastPlayed < NOW() - INTERVAL $Days DAY ORDER BY lastPlayed") @('id', 'title', 'year', 'last', 'days', 'path', 'file')
    foreach ($m in $movies) {
        $local = ConvertTo-LocalPath ($m.path + $m.file) $shares
        $targets = @(Get-MovieTargets $local $shares)
        $size = 0; foreach ($t in $targets) { $size += Get-FolderSize $t }
        $out += [pscustomobject]@{ key = "movie:$($m.id)"; kind = 'movie'; title = "$($m.title)$(if ($m.year) { " ($($m.year))" })"
                                   last = $m.last; days = [int]$m.days; size = $size; targets = $targets; exists = ($targets.Count -gt 0)
                                   where = $(if ($targets.Count -eq 1 -and (Test-Path $targets[0] -PathType Container)) { $targets[0] } elseif ($local) { $local } else { $m.path + $m.file }) }
    }
    $shows = Rows ("SELECT idShow, c00, LEFT(lastPlayed, 10), DATEDIFF(NOW(), lastPlayed), strPath, totalCount FROM $db.tvshow_view " +
                   "WHERE totalCount > 0 AND watchedcount >= totalCount AND lastPlayed < NOW() - INTERVAL $Days DAY ORDER BY lastPlayed") @('id', 'title', 'last', 'days', 'path', 'episodes')
    foreach ($s in $shows) {
        $local = ConvertTo-LocalPath $s.path $shares
        $ok = $local -and (Test-Path $local -PathType Container) -and -not ($shares | Where-Object { $local.TrimEnd('\') -ieq $_.TrimEnd('\') })
        $out += [pscustomobject]@{ key = "tvshow:$($s.id)"; kind = 'tvshow'; title = "$($s.title) (all $($s.episodes) episodes watched)"
                                   last = $s.last; days = [int]$s.days; size = $(if ($ok) { Get-FolderSize $local } else { 0 })
                                   targets = $(if ($ok) { @($local) } else { @() }); exists = [bool]$ok; where = $(if ($local) { $local } else { $s.path }) }
    }
    return ,$out
}

function Remove-CleanupItems([string[]]$Keys, [int]$Days, [bool]$Unmonitor) {
    $items = @(Get-CleanupCandidates $Days | Where-Object { $Keys -contains $_.key -and $_.exists })
    if (-not $items) { throw 'Nothing to remove (the list changed; refresh and try again)' }
    Add-Type -AssemblyName Microsoft.VisualBasic
    if ($items.Count -gt 8) {
        # The user picked many items on purpose: let the next library clean remove them from the library.
        Q "CALL kodi_shared.allow_mass_delete(30, 'PC dashboard cleanup')" | Out-Null
        Add-Activity $bin $cnf 'guard' 'Mass removal allowed for 30 minutes (cleanup)' 'PC dashboard'
    }
    $done = 0; $notes = @()
    foreach ($it in $items) {
        foreach ($t in $it.targets) {
            if (Test-Path $t -PathType Container) {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($t, 'OnlyErrorDialogs', 'SendToRecycleBin')
            } elseif (Test-Path $t -PathType Leaf) {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($t, 'OnlyErrorDialogs', 'SendToRecycleBin')
            }
        }
        Add-Activity $bin $cnf 'cleanup' "Moved to the Recycle Bin: $($it.title)" 'PC dashboard'
        if ($Unmonitor) { $n = Set-ArrUnmonitored $it; if ($n) { $notes += $n } }
        $done++
    }
    # Ask the TVs for a library clean now (the first TV that is on runs it within 5 minutes).
    Q "UPDATE kodi_shared.tasks SET last_finished = NULL WHERE task = 'clean'" | Out-Null
    return "Moved $done item(s) to the Recycle Bin. The library entries go at the next clean (a TV that is on runs it within 5 minutes)." +
           $(if ($notes) { ' ' + ($notes -join ' ') } else { '' })
}

# ---------------------------------------------------------------- file health
function Get-Health {
    $db = Get-VideoDb
    if (-not $db) { return @{ available = $false } }
    $shares = Get-Shares
    $rows = Rows ("SELECT 'movie', CONCAT_WS(' ', c00, CONCAT('(', NULLIF(LEFT(premiered, 4), ''), ')')), strPath, strFileName, idFile FROM $db.movie_view " +
                  "UNION ALL SELECT 'episode', CONCAT(strTitle, ' S', LPAD(c12, 2, '0'), 'E', LPAD(c13, 2, '0')), strPath, strFileName, idFile " +
                  "FROM $db.episode_view") @('kind', 'title', 'path', 'file', 'idfile')
    $embedded = @{}
    foreach ($r in (Q "SELECT DISTINCT idFile FROM $db.streamdetails WHERE iStreamType = 2")) { $embedded[$r[0]] = $true }
    $known = @{}; $missing = @(); $noSubs = @(); $unmapped = 0
    foreach ($r in $rows) {
        $local = ConvertTo-LocalPath ($r.path + $r.file) $shares
        if (-not $local) { $unmapped++; continue }
        $known[$local.ToLower()] = $true
        if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {
            $missing += [pscustomobject]@{ kind = $r.kind; title = $r.title; path = $local }; continue
        }
        if ($r.kind -eq 'movie' -and -not $embedded[$r.idfile]) {
            $dir = Split-Path $local -Parent; $base = [IO.Path]::GetFileNameWithoutExtension($local)
            $side = Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                    Where-Object { $script:SubExt -contains $_.Extension.ToLower() -and $_.Name.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) }
            if (-not $side) { $noSubs += [pscustomobject]@{ title = $r.title; path = $local } }
        }
    }
    $dups = Rows ("SELECT CONCAT_WS(' ', c00, CONCAT('(', NULLIF(LEFT(premiered, 4), ''), ')')), COUNT(*), GROUP_CONCAT(strFileName SEPARATOR ' | ') " +
                  "FROM $db.movie_view GROUP BY c00, LEFT(premiered, 4) HAVING COUNT(*) > 1") @('title', 'count', 'files')
    $notIn = @()
    foreach ($s in $shares) {
        Get-ChildItem -LiteralPath $s -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { (Test-IsVideo $_) -and $_.FullName -notmatch '(?i)\\(extras|featurettes|behind the scenes|deleted scenes|trailers|samples?)\\' -and -not $known[$_.FullName.ToLower()] } |
            Select-Object -First 300 | ForEach-Object {
                $notIn += [pscustomobject]@{ path = $_.FullName; size = $_.Length; modified = $_.LastWriteTime.ToString('yyyy-MM-dd') } }
    }
    return [ordered]@{ available = $true; checked = (Get-Date -Format 'yyyy-MM-dd HH:mm'); files = $rows.Count; unmapped = $unmapped
                       shares = @($shares); missing = $missing; duplicates = $dups; no_subtitles = $noSubs; not_in_library = $notIn }
}

# ---------------------------------------------------------------- posters of removed titles
# Copies the posters of the library's movies and TV shows into kodi_shared.art_cache, by the title the history and
# the removals record, so a title still has its poster after it is deleted (Kodi drops the art with it).
function Update-ArtCache {
    $db = Get-VideoDb
    if (-not $db -or -not (Q "SHOW TABLES FROM kodi_shared LIKE 'art_cache'")) { return }
    $art = { param($id, $type, $kind) "(SELECT a.url FROM $db.art a WHERE a.media_id = $id AND a.media_type = '$kind' AND a.type = '$type' LIMIT 1)" }
    $upd = " ON DUPLICATE KEY UPDATE poster = IFNULL(VALUES(poster), poster), fanart = IFNULL(VALUES(fanart), fanart), seen = NOW()"
    Q ("INSERT INTO kodi_shared.art_cache (title, kind, poster, fanart, seen) " +
       "SELECT LEFT(CONCAT_WS(' ', m.c00, CONCAT('(', NULLIF(LEFT(m.premiered, 4), ''), ')')), 255), 'movie', " +
       "$(& $art 'm.idMovie' 'poster' 'movie'), $(& $art 'm.idMovie' 'fanart' 'movie'), NOW() " +
       "FROM $db.movie m WHERE IFNULL(m.c00, '') <> ''" + $upd) | Out-Null
    Q ("INSERT INTO kodi_shared.art_cache (title, kind, poster, fanart, seen) " +
       "SELECT LEFT(t.c00, 255), 'tvshow', $(& $art 't.idShow' 'poster' 'tvshow'), $(& $art 't.idShow' 'fanart' 'tvshow'), NOW() " +
       "FROM $db.tvshow t WHERE IFNULL(t.c00, '') <> ''" + $upd) | Out-Null
    Q "DELETE FROM kodi_shared.art_cache WHERE seen < NOW() - INTERVAL 400 DAY" | Out-Null
}

# SQL for the cached poster of a title as the history records it: the movie or show itself, or for an episode
# ("Show S01E02 - Title") its show. NULL when there is no cache yet.
function Get-ArtCacheSql([string]$TitleExpr, [string]$KindExpr) {
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'art_cache'")) { return 'NULL' }
    return "(SELECT c.poster FROM kodi_shared.art_cache c WHERE c.title = LEFT($TitleExpr, 255) OR ($KindExpr = 'episode' AND c.kind = 'tvshow' " +
           "AND $TitleExpr LIKE CONCAT(REPLACE(REPLACE(c.title, '%', '\\%'), '_', '\\_'), ' S%')) ORDER BY c.kind = 'tvshow' LIMIT 1)"
}

# ---------------------------------------------------------------- diagnostics: slow library lists
# MariaDB's slow query log, on for a set time (kodi_shared.meta 'slowlog_until'), written to the table
# mysql.slow_log so the dashboard can show it. The settings it had before are kept in 'slowlog_prev' (as on/seconds/output) and put
# back when the time is up. Run by the agent (every 15 min) and the dashboard. Note: a connection keeps the
# threshold it had when it opened, so a TV's queries are included once Kodi is opened again on it.
$script:SlowLogSeconds = '0.5'
function Get-MetaValue([string]$Key) {
    $r = Q "SELECT v FROM kodi_shared.meta WHERE k = '$Key'"
    if ($r -and $r.Count) { return [string]$r[0][0] } else { return '' }
}
function Set-MetaValue([string]$Key, [string]$Value) {
    Q "INSERT INTO kodi_shared.meta (k, v) VALUES ('$Key', '$(ConvertTo-SqlText $Value 200)') ON DUPLICATE KEY UPDATE v = VALUES(v)" | Out-Null
}
function Update-SlowLog {
    $until = Get-MetaValue 'slowlog_until'
    $prev = Get-MetaValue 'slowlog_prev'
    $end = $until -as [datetime]
    $on = [bool]($end -and $end -gt (Get-Date))
    $cur = (Q "SELECT @@GLOBAL.slow_query_log, @@GLOBAL.long_query_time, @@GLOBAL.log_output")[0]
    if ($on) {
        if (-not $prev) { $prev = "$($cur[0])/$($cur[1])/$($cur[2])"; Set-MetaValue 'slowlog_prev' $prev }
        $out = [string]$cur[2]
        # Only when something differs: the dashboard calls this every minute.
        $set = ([string]$cur[0] -eq '1') -and ([string]$cur[2] -match 'TABLE') -and ([double]::Parse([string]$cur[1], [Globalization.CultureInfo]::InvariantCulture) -eq [double]::Parse($script:SlowLogSeconds, [Globalization.CultureInfo]::InvariantCulture))
        if ($out -notmatch 'TABLE') { $out = $(if ($out -eq 'NONE' -or -not $out) { 'TABLE' } else { "$out,TABLE" }) }
        if (-not $set) { Q ("SET GLOBAL log_output = '$out'; SET GLOBAL long_query_time = $script:SlowLogSeconds; SET GLOBAL slow_query_log = 1") | Out-Null }
    } elseif ($prev) {
        $p = $prev.Split("/")
        $lqt = $(if ($p.Count -ge 2 -and $p[1] -match '^[\d.]+$') { $p[1] } else { '10' })
        $out = $(if ($p.Count -ge 3 -and $p[2] -match '^[A-Z,]+$') { $p[2] } else { 'FILE' })
        Q ("SET GLOBAL slow_query_log = $(if ($p[0] -eq '1') { 1 } else { 0 }); SET GLOBAL long_query_time = $lqt; " +
           "SET GLOBAL log_output = '$out'") | Out-Null
        Set-MetaValue 'slowlog_prev' ''
    }
    return $on
}
function Start-SlowLog([int]$Hours = 24) {
    Set-MetaValue 'slowlog_until' ((Get-Date).AddHours($Hours).ToString('yyyy-MM-dd HH:mm:ss'))
    Update-SlowLog | Out-Null
    return "MariaDB records slow queries (over $script:SlowLogSeconds s) for the next $Hours hours. Reopen Kodi on the TVs so their queries are included."
}

# What the TVs measured when opening library lists, and the slowest queries recorded.
function Get-Diagnostics {
    $res = [ordered]@{ open_available = $false; summary = @(); recent = @(); slow = @(); slow_until = ''; slow_on = $false }
    try { $res.slow_on = Update-SlowLog; $res.slow_until = Get-MetaValue 'slowlog_until' } catch { }
    if (Q "SHOW TABLES FROM kodi_shared LIKE 'open_times'") {
        $res.open_available = $true
        $res.summary = Rows ("SELECT tv, COUNT(*), SUM(loading > 0), IFNULL(ROUND(AVG(NULLIF(loading, 0)), 1), 0), MAX(loading), SUM(focus_fixed) " +
                             "FROM kodi_shared.open_times WHERE ts > NOW() - INTERVAL 7 DAY GROUP BY tv ORDER BY tv") @('tv', 'opens', 'with_loading', 'avg_loading', 'max_loading', 'focus_fixed')
        $res.recent = Rows ("SELECT DATE_FORMAT(ts, '%Y-%m-%d %H:%i:%s'), tv, content, label, loading, focus_fixed FROM kodi_shared.open_times " +
                            "ORDER BY id DESC LIMIT 40") @('ts', 'tv', 'content', 'label', 'loading', 'focus_fixed')
    }
    try {
        # Who ran it: a TV (by its address, shown as its name) or the PC itself. Newlines and tabs out of the text.
        $names = @{}
        foreach ($c in (Q "SELECT IFNULL(ip, ''), name FROM kodi_shared.clients")) { if ($c[0]) { $names[[string]$c[0]] = [string]$c[1] } }
        $rows = Rows ("SELECT DATE_FORMAT(start_time, '%Y-%m-%d %H:%i:%s'), user_host, ROUND(TIME_TO_SEC(query_time), 2), rows_examined, " +
                      "LEFT(REPLACE(REPLACE(REPLACE(CONVERT(sql_text USING utf8mb4), CHAR(10), ' '), CHAR(13), ' '), CHAR(9), ' '), 400) " +
                      "FROM mysql.slow_log WHERE start_time > NOW() - INTERVAL 7 DAY ORDER BY query_time DESC LIMIT 40") @('ts', 'who', 'seconds', 'rows', 'sql')
        foreach ($r in $rows) {
            $ip = $(if ("$($r.who)" -match '\[([0-9a-fA-F.:]+)\]') { $Matches[1] } else { '' })
            $r.who = $(if ($ip -and $names.ContainsKey($ip)) { $names[$ip] } elseif ($ip -in '127.0.0.1', '::1', '') { 'PC' } else { 'other' })
        }
        $res.slow = $rows
    } catch { }
    return $res
}

# ---------------------------------------------------------------- Radarr / Sonarr
function Invoke-Arr([string]$Service, [string]$Path, [string]$Method = 'GET', $Body = $null, [int]$TimeoutSec = 8) {
    $c = (Get-DashConfig).$Service
    if (-not $c -or -not $c.url -or -not $c.key) { return $null }
    $req = @{ Uri = ($c.url.TrimEnd('/') + $Path); Headers = @{ 'X-Api-Key' = $c.key }; TimeoutSec = $TimeoutSec; Method = $Method }
    if ($Body) { $req.Body = ($Body | ConvertTo-Json -Depth 5 -Compress); $req.ContentType = 'application/json' }
    $result = Invoke-RestMethod @req
    # Windows PowerShell 5.1 hands a JSON list over as ONE object (the whole array); emit its items one by one
    # so callers get one entry per movie/episode (an empty list emits nothing).
    if ($result -is [System.Array]) { foreach ($x in $result) { $x } } else { $result }
}

# A small poster for a Radarr movie or a Sonarr series: the public address Radarr/Sonarr scraped (TMDB / TheTVDB),
# never their own /MediaCover address, which needs the API key. TMDB images are asked in a small size.
function Get-ArrPoster($Images) {
    $img = @($Images) | Where-Object { $_ -and $_.coverType -eq 'poster' -and $_.remoteUrl } | Select-Object -First 1
    if (-not $img) { return $null }
    $u = "$($img.remoteUrl)"
    if ($u -notmatch '^https://') { return $null }
    if ($u -match '^https://image\.tmdb\.org/t/p/[^/]+/(.+)$') { return "https://image.tmdb.org/t/p/w92/$($Matches[1])" }
    return $u
}

function Get-ArrOverview {
    $cfg = Get-DashConfig
    $today = (Get-Date).ToString('yyyy-MM-dd'); $in30 = (Get-Date).AddDays(30).ToString('yyyy-MM-dd'); $in14 = (Get-Date).AddDays(14).ToString('yyyy-MM-dd')
    $res = [ordered]@{ radarr = [ordered]@{ configured = [bool]($cfg.radarr.url) }; sonarr = [ordered]@{ configured = [bool]($cfg.sonarr.url) } }
    if ($res.radarr.configured) {
        try {
            $res.radarr.upcoming = @(Invoke-Arr 'radarr' "/api/v3/calendar?start=$today&end=$in30&unmonitored=false" | ForEach-Object {
                $date = @($_.digitalRelease, $_.physicalRelease, $_.inCinemas) | Where-Object { $_ } | Select-Object -First 1
                [pscustomobject]@{ title = "$($_.title) ($($_.year))"; date = $(if ($date) { ([datetime]$date).ToString('yyyy-MM-dd') } else { '' })
                                   type = $(if ($_.digitalRelease) { 'digital' } elseif ($_.physicalRelease) { 'disc' } else { 'cinema' }); has_file = [bool]$_.hasFile
                                   poster = (Get-ArrPoster $_.images) } } |
                Sort-Object date)
            $records = @((Invoke-Arr 'radarr' '/api/v3/queue?pageSize=50&includeMovie=true').records)
            $res.radarr.queue = @($records | Where-Object { $_ } | ForEach-Object {
                [pscustomobject]@{ title = $(if ($_.movie) { "$($_.movie.title) ($($_.movie.year))" } else { $_.title }); status = $_.status
                                   state = $_.trackedDownloadState; size = [long]$_.size; left = [long]$_.sizeleft; eta = "$($_.timeleft)"
                                   poster = $(if ($_.movie) { Get-ArrPoster $_.movie.images } else { $null }) } })
            # Waiting for download: monitored movies without a file that are not downloading now (Radarr's
            # Wanted > Missing). Released ones are what Radarr is searching for; the calendar only lists future dates.
            $inQueue = @{}
            # Unreleased movies already listed in Coming soon (next 30 days) are not repeated here.
            $soon = @{}; foreach ($u in $res.radarr.upcoming) { $soon[$u.title] = $true }
            foreach ($r in $records) { if ($r -and $r.movieId) { $inQueue["$($r.movieId)"] = $true } }
            $res.radarr.waiting = @(Invoke-Arr 'radarr' '/api/v3/movie' -TimeoutSec 15 |
                Where-Object { $_ -and $_.monitored -and -not $_.hasFile -and -not $inQueue["$($_.id)"] -and ($_.isAvailable -or -not $soon["$($_.title) ($($_.year))"]) } | ForEach-Object {
                    $rel = @($_.digitalRelease, $_.physicalRelease, $_.inCinemas) | Where-Object { $_ } | Select-Object -First 1
                    [pscustomobject]@{ title = "$($_.title) ($($_.year))"; released = [bool]$_.isAvailable
                                       date = $(if ($rel) { ([datetime]$rel).ToString('yyyy-MM-dd') } else { '' })
                                       added = $(if ($_.added) { ([datetime]$_.added).ToString('yyyy-MM-dd') } else { '' })
                                       poster = (Get-ArrPoster $_.images) } } |
                Sort-Object @{ e = { -not $_.released } }, added | Select-Object -First 100)
        } catch { $res.radarr.error = $_.Exception.Message }
    }
    if ($res.sonarr.configured) {
        try {
            $res.sonarr.upcoming = @(Invoke-Arr 'sonarr' "/api/v3/calendar?start=$today&end=$in14&includeSeries=true" | ForEach-Object {
                [pscustomobject]@{ title = ('{0} S{1:00}E{2:00} - {3}' -f $_.series.title, $_.seasonNumber, $_.episodeNumber, $_.title)
                                   date = $(if ($_.airDateUtc) { ([datetime]$_.airDateUtc).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else { '' }); has_file = [bool]$_.hasFile
                                   poster = $(if ($_.series) { Get-ArrPoster $_.series.images } else { $null }) } })
            $res.sonarr.queue = @((Invoke-Arr 'sonarr' '/api/v3/queue?pageSize=50&includeSeries=true&includeEpisode=true').records | ForEach-Object {
                $t = if ($_.series -and $_.episode) { '{0} S{1:00}E{2:00}' -f $_.series.title, $_.episode.seasonNumber, $_.episode.episodeNumber } else { $_.title }
                [pscustomobject]@{ title = $t; status = $_.status; state = $_.trackedDownloadState; size = [long]$_.size; left = [long]$_.sizeleft; eta = "$($_.timeleft)"
                                   poster = $(if ($_.series) { Get-ArrPoster $_.series.images } else { $null }) } })
        } catch { $res.sonarr.error = $_.Exception.Message }
    }
    return $res
}

function Save-ArrConfig([string]$Service, [string]$Url, [string]$Key, [bool]$Disconnect) {
    if ($Service -notin @('radarr', 'sonarr')) { throw 'Unknown service' }
    $name = (Get-Culture).TextInfo.ToTitleCase($Service)
    $cfg = Get-DashConfig
    if ($Disconnect) {
        if ($cfg.PSObject.Properties[$Service]) { $cfg.PSObject.Properties.Remove($Service) }
        Save-DashConfig $cfg
        return "$name disconnected."
    }
    # An empty address means the usual one on this PC.
    if (-not $Url) { $Url = if ($Service -eq 'radarr') { 'http://localhost:7878' } else { 'http://localhost:8989' } }
    if ($Url -notmatch '^[a-zA-Z]+://') { $Url = "http://$Url" }
    if ($Url -notmatch '^https?://[^\s]+$') { throw 'The address must start with http:// or https://' }
    $old = $cfg.$Service
    if (-not $Key -and $old) { $Key = $old.key }   # keep the saved key when the field is left empty
    if (-not $Key) { throw "Paste the API key ($name > Settings > General > Security > API Key)" }
    if ($Key -notmatch '^[A-Za-z0-9]{20,64}$') { throw "The API key looks wrong ($name > Settings > General > Security > API Key)" }
    try { $status = Invoke-RestMethod -Uri ($Url.TrimEnd('/') + '/api/v3/system/status') -Headers @{ 'X-Api-Key' = $Key } -TimeoutSec 8 }
    catch {
        $code = $_.Exception.Response.StatusCode.value__
        if ($code -eq 401) { throw "$name refused the API key. Copy it again from $name > Settings > General." }
        throw "Could not reach $name at $Url ($($_.Exception.Message)). Is the address right and is $name running?"
    }
    Set-Prop $cfg $Service ([pscustomobject]@{ url = $Url.TrimEnd('/'); key = $Key })
    Save-DashConfig $cfg
    return "Connected to $($status.appName) $($status.version)."
}

function Set-ArrUnmonitored($Item) {
    try {
        $folder = $Item.where.TrimEnd('\')
        if ($Item.kind -eq 'movie' -and (Get-DashConfig).radarr) {
            $m = @(Invoke-Arr 'radarr' '/api/v3/movie') | Where-Object { $_.path.TrimEnd('\') -ieq $folder } | Select-Object -First 1
            if ($m) { Invoke-Arr 'radarr' '/api/v3/movie/editor' 'PUT' @{ movieIds = @($m.id); monitored = $false } | Out-Null; return "Unmonitored in Radarr: $($m.title)." }
        }
        if ($Item.kind -eq 'tvshow' -and (Get-DashConfig).sonarr) {
            $s = @(Invoke-Arr 'sonarr' '/api/v3/series') | Where-Object { $_.path.TrimEnd('\') -ieq $folder } | Select-Object -First 1
            if ($s) { Invoke-Arr 'sonarr' '/api/v3/series/editor' 'PUT' @{ seriesIds = @($s.id); monitored = $false } | Out-Null; return "Unmonitored in Sonarr: $($s.title)." }
        }
    } catch { return "Could not unmonitor $($Item.title): $($_.Exception.Message)" }
    return $null
}

# ---------------------------------------------------------------- phone access (read-only, PIN)
function Get-LanUrls {
    @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
      Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
      ForEach-Object { "http://$($_.IPAddress):$script:PhonePort/" })
}

function Get-PinHash([string]$Pin, [string]$Salt) {
    $sha = [Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$Salt|$Pin"))) -replace '-', '').ToLower()
}

function Get-PhoneStatus {
    $p = (Get-DashConfig).phone
    $task = Get-ScheduledTask -TaskName $script:PhoneTask -ErrorAction SilentlyContinue
    return [ordered]@{ enabled = [bool]$p.enabled; has_pin = [bool]$p.pin_hash; urls = @(Get-LanUrls)
                       running = [bool]($task -and $task.State -eq 'Running'); installed = [bool]$task }
}

function Set-PhoneAccess([bool]$Enabled, [string]$Pin) {
    $cfg = Get-DashConfig
    $p = if ($cfg.phone) { $cfg.phone } else { [pscustomobject]@{} }
    if ($Pin) {
        if ($Pin -notmatch '^\d{4,8}$') { throw 'The PIN must have 4 to 8 digits' }
        $salt = [guid]::NewGuid().ToString('N')
        Set-Prop $p 'pin_salt' $salt; Set-Prop $p 'pin_hash' (Get-PinHash $Pin $salt)
    }
    if ($Enabled -and -not $p.pin_hash) { throw 'Choose a PIN first' }
    Set-Prop $p 'enabled' $Enabled
    Set-Prop $cfg 'phone' $p
    Save-DashConfig $cfg
    Get-NetFirewallRule -DisplayName $script:PhoneRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    $task = Get-ScheduledTask -TaskName $script:PhoneTask -ErrorAction SilentlyContinue
    if ($Enabled) {
        New-NetFirewallRule -DisplayName $script:PhoneRule -Direction Inbound -Protocol TCP -LocalPort $script:PhonePort `
            -RemoteAddress LocalSubnet -Action Allow -Profile Any | Out-Null
        if (-not $task) { throw 'The phone dashboard task is missing: run KodiSharedLibrary-Setup 1.4.0 or newer' }
        Stop-ScheduledTask -TaskName $script:PhoneTask -ErrorAction SilentlyContinue
        Start-ScheduledTask -TaskName $script:PhoneTask
        Add-Activity $bin $cnf 'setting' 'Phone dashboard turned on' 'PC dashboard'
        return 'Phone access is on.'
    }
    if ($task) { Stop-ScheduledTask -TaskName $script:PhoneTask -ErrorAction SilentlyContinue }
    Add-Activity $bin $cnf 'setting' 'Phone dashboard turned off' 'PC dashboard'
    return 'Phone access is off.'
}

# ---------------------------------------------------------------- demo data for these features
function Get-DemoStats {
    $months = 0..11 | ForEach-Object { (Get-Date).AddMonths(-11 + $_).ToString('yyyy-MM') }
    $i = 0
    return [ordered]@{ available = $true; movie_hours = 41.5; episode_hours = 96.2
        added = @($months | ForEach-Object { $i++; [pscustomobject]@{ month = $_; movies = [string](($i * 3) % 7 + 1); episodes = [string](($i * 5) % 11 + 2) } })
        watched = @($months | ForEach-Object { $i++; [pscustomobject]@{ month = $_; movies = [string](($i * 2) % 5); episodes = [string](($i * 7) % 13) } })
        by_tv = @([pscustomobject]@{ client = 'kodi@192.168.1.216'; movies = '9'; episodes = '31' }, [pscustomobject]@{ client = 'kodi@192.168.1.212'; movies = '4'; episodes = '12' })
        genres = @(@('Drama', 9), @('Thriller', 7), @('Science Fiction', 5), @('Comedy', 3), @('Action', 3)) | ForEach-Object { [pscustomobject]@{ genre = $_[0]; count = $_[1] } }
        waiting = @([pscustomobject]@{ title = 'The Ugly Stepsister'; year = '2025'; added = '2025-05-23'; days = '190'; id = '3'; poster = '/logo.png'; fanart = $null },
                    [pscustomobject]@{ title = 'The Secret Agent'; year = '2025'; added = '2026-03-27'; days = '247'; id = '5'; poster = $null; fanart = $null }) }
}

function Get-DemoCleanup {
    return @([pscustomobject]@{ key = 'movie:3'; kind = 'movie'; title = 'Mickey 17 (2025)'; last = '2026-06-02'; days = 180; size = 15032385536; exists = $true; where = 'G:\MEDIA\MOVIES\Mickey 17 (2025)' },
             [pscustomobject]@{ key = 'movie:7'; kind = 'movie'; title = 'The Martian (2015)'; last = '2026-04-11'; days = 232; size = 9663676416; exists = $true; where = 'G:\MEDIA\MOVIES\The Martian (2015)' },
             [pscustomobject]@{ key = 'tvshow:5'; kind = 'tvshow'; title = 'Black Doves (all 12 episodes watched)'; last = '2026-02-20'; days = 282; size = 21474836480; exists = $true; where = 'G:\MEDIA\SERIES\Black Doves' })
}

function Get-DemoDiagnostics {
    $now = Get-Date
    return [ordered]@{ open_available = $true; slow_on = $true; slow_until = $now.AddHours(20).ToString('yyyy-MM-dd HH:mm:ss')
        summary = @([pscustomobject]@{ tv = 'KODI SALA'; opens = '42'; with_loading = '30'; avg_loading = '1.8'; max_loading = '4.2'; focus_fixed = '27' },
                    [pscustomobject]@{ tv = 'KODI PAIS'; opens = '12'; with_loading = '2'; avg_loading = '0.4'; max_loading = '0.6'; focus_fixed = '0' })
        recent = @([pscustomobject]@{ ts = $now.AddMinutes(-3).ToString('yyyy-MM-dd HH:mm:ss'); tv = 'KODI SALA'; content = 'episodes'; label = 'Season 2'; loading = '2.3'; focus_fixed = '1' },
                   [pscustomobject]@{ ts = $now.AddMinutes(-3).ToString('yyyy-MM-dd HH:mm:ss'); tv = 'KODI SALA'; content = 'seasons'; label = 'Reacher'; loading = '1.9'; focus_fixed = '1' },
                   [pscustomobject]@{ ts = $now.AddMinutes(-40).ToString('yyyy-MM-dd HH:mm:ss'); tv = 'KODI PAIS'; content = 'tvshows'; label = 'TV shows'; loading = '0.0'; focus_fixed = '0' })
        slow = @([pscustomobject]@{ ts = $now.AddMinutes(-3).ToString('yyyy-MM-dd HH:mm:ss'); who = 'KODI SALA'; seconds = '2.10'; rows = '48211'; sql = 'SELECT * FROM episode_view WHERE idShow = 12 ...' },
                 [pscustomobject]@{ ts = $now.AddMinutes(-15).ToString('yyyy-MM-dd HH:mm:ss'); who = 'PC'; seconds = '0.84'; rows = '9120'; sql = 'INSERT INTO kodi_shared.art_cache ...' }) }
}

function Get-DemoHealth {
    return [ordered]@{ available = $true; checked = (Get-Date -Format 'yyyy-MM-dd HH:mm'); files = 59; unmapped = 0; shares = @('G:\MEDIA')
        missing = @([pscustomobject]@{ kind = 'movie'; title = 'Primetime (2026)'; path = 'G:\MEDIA\MOVIES\Primetime (2026)\Primetime (2026) WEBDL-2160p.mp4' })
        duplicates = @([pscustomobject]@{ title = 'Crime 101 (2026)'; count = '2'; files = 'Crime 101 (2026) 1080p.mkv | Crime 101 (2026) 2160p.mkv' })
        no_subtitles = @([pscustomobject]@{ title = 'Tuner (2026)'; path = 'G:\MEDIA\MOVIES\Tuner (2026)\Tuner (2026).mkv' })
        not_in_library = @([pscustomobject]@{ path = 'G:\MEDIA\MOVIES\Sinners 2025\Sinners.2025.2160p.mkv'; size = 18253611008; modified = '2026-11-27' }) }
}

function Get-DemoArr {
    return [ordered]@{
        radarr = [ordered]@{ configured = $true
            upcoming = @([pscustomobject]@{ title = 'Avatar: Fire and Ash (2025)'; date = (Get-Date).AddDays(6).ToString('yyyy-MM-dd'); type = 'digital'; has_file = $false })
            queue = @([pscustomobject]@{ title = 'Sinners (2025)'; status = 'downloading'; state = 'downloading'; size = 18253611008; left = 6253611008; eta = '00:42:10' })
            waiting = @([pscustomobject]@{ title = 'Bugonia (2025)'; released = $true; date = '2025-12-09'; added = (Get-Date).AddDays(-3).ToString('yyyy-MM-dd') },
                        [pscustomobject]@{ title = 'The Running Man (2025)'; released = $true; date = '2026-01-06'; added = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd') },
                        [pscustomobject]@{ title = 'Dune: Part Three (2026)'; released = $false; date = '2026-12-18'; added = (Get-Date).AddDays(-10).ToString('yyyy-MM-dd') }) }
        sonarr = [ordered]@{ configured = $true
            upcoming = @([pscustomobject]@{ title = 'Reacher S03E03 - Ghosts'; date = (Get-Date).AddDays(2).ToString('yyyy-MM-dd') + ' 09:00'; has_file = $false })
            queue = @() } }
}
