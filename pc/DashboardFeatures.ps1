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
# Most watched genres of the last 12 months, TV shows and movies apart. Each show counts once in each of its genres
# from its first episode watched (not once per episode: a long show would hide everything else), and each movie once
# even when watched again. From the history, which keeps the genres of titles deleted since (setup 1.5.21 / add-on
# 1.5.21), plus the library for plays from before the history began ($First).
function Get-WatchedGenres([string]$Db, [string]$First, [bool]$Details) {
    $seen = @{ movie = @{}; episode = @{} }   # kind -> genre -> the titles that have it
    $rows = @()
    $recent = "> NOW() - INTERVAL 12 MONTH"
    foreach ($r in (Q ("SELECT DISTINCT 'movie', CONCAT_WS(' ', m.c00, CONCAT('(', NULLIF(LEFT(m.premiered, 4), ''), ')')), g.name FROM $Db.movie_view m " +
                       "JOIN $Db.genre_link gl ON gl.media_type = 'movie' AND gl.media_id = m.idMovie JOIN $Db.genre g ON g.genre_id = gl.genre_id " +
                       "WHERE m.playCount > 0 AND m.lastPlayed < '$First' AND m.lastPlayed $recent UNION " +
                       "SELECT DISTINCT 'episode', t.c00, g.name FROM $Db.episode_view e JOIN $Db.tvshow t ON t.idShow = e.idShow " +
                       "JOIN $Db.genre_link gl ON gl.media_type = 'tvshow' AND gl.media_id = e.idShow JOIN $Db.genre g ON g.genre_id = gl.genre_id " +
                       "WHERE e.playCount > 0 AND e.lastPlayed < '$First' AND e.lastPlayed $recent"))) { $rows += ,$r }
    if ($Details) {
        foreach ($r in (Q ("SELECT DISTINCT detail, item, genre FROM kodi_shared.activity WHERE kind = 'watched' AND detail IN ('movie', 'episode') " +
                           "AND item NOT LIKE 'plugin://%' AND IFNULL(genre, '') <> '' AND ts $recent"))) { $rows += ,$r }
    }
    foreach ($r in $rows) {
        $kind = "$($r[0])"; $title = "$($r[1])"
        if (-not $title -or -not $seen.ContainsKey($kind)) { continue }
        # The history names an episode "Show S01E08 - Title": the show is what comes before.
        if ($kind -eq 'episode') { $title = $title -replace ' S[\d?]+E[\d?]+( - .*)?$', '' }
        foreach ($g in ("$($r[2])" -split '\s*/\s*')) {
            if (-not $g) { continue }
            if (-not $seen[$kind].ContainsKey($g)) { $seen[$kind][$g] = @{} }
            $seen[$kind][$g][$title] = $true
        }
    }
    $top = @{}
    foreach ($kind in 'movie', 'episode') {
        $top[$kind] = @($seen[$kind].GetEnumerator() | Sort-Object @{ Expression = { $_.Value.Count }; Descending = $true }, @{ Expression = { $_.Key } } |
                        Select-Object -First 8 | ForEach-Object { [pscustomobject]@{ genre = $_.Key; count = $_.Value.Count } })
    }
    return [pscustomobject]@{ shows = $top['episode']; movies = $top['movie'] }
}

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
        $byTv = Get-WatchedByTv $w
    }
    $genres = Get-WatchedGenres $db $first $details
    # With the poster and fanart, for the banner and the list on the Statistics page (Kodi's own art addresses).
    $waiting = Rows ("SELECT v.c00, IFNULL(LEFT(v.premiered, 4), ''), LEFT(v.dateAdded, 10), DATEDIFF(NOW(), v.dateAdded), v.idMovie, " +
                     "IFNULL((SELECT a.url FROM $db.art a WHERE a.media_id = v.idMovie AND a.media_type = 'movie' AND a.type = 'poster' LIMIT 1), ''), " +
                     "IFNULL((SELECT a.url FROM $db.art a WHERE a.media_id = v.idMovie AND a.media_type = 'movie' AND a.type = 'fanart' LIMIT 1), '') " +
                     "FROM $db.movie_view v WHERE IFNULL(v.playCount, 0) = 0 AND IFNULL(v.resumeTimeInSeconds, 0) = 0 ORDER BY v.dateAdded LIMIT 10") @('title', 'year', 'added', 'days', 'id', 'poster', 'fanart')
    if (Get-Command Convert-ArtUrl -ErrorAction SilentlyContinue) {
        foreach ($r in $waiting) { $r.poster = Convert-ArtUrl $r.poster 'w154'; $r.fanart = Convert-ArtUrl $r.fanart 'w1280' }
    }
    # The last 7 days and the disks: each on its own, so a problem there does not hide the rest of the page.
    $week = $null; $disks = @(); $old = @(); $tvs = @()
    if ($act) { try { $old = Get-OldAddresses; $tvs = Rows "SELECT device_id, IFNULL(name, ''), IFNULL(ip, '') FROM kodi_shared.clients ORDER BY name" @('device', 'name', 'ip') } catch { } }
    if ($act) { try { $week = Get-WeekSummary $details } catch { } }
    try { $disks = Get-DiskForecast } catch { }
    return [ordered]@{ available = $true; week = $week; disks = $disks; movie_hours = [math]::Round(([double]$h[0] + [double]$h[2]) / 3600, 1)
                       episode_hours = [math]::Round(([double]$h[1] + [double]$h[3]) / 3600, 1)
                       added = $added; watched = $watched; by_tv = $byTv; old_addresses = $old; tvs = $tvs; genres = $genres; waiting = $waiting }
}

# ---------------------------------------------------------------- disk space and the last 7 days
# The disks that hold the library (the roots of the shares), with their free space now.
function Get-MediaDrives {
    $roots = @()
    foreach ($s in (Get-Shares)) { try { $r = [IO.Path]::GetPathRoot($s); if ($r -and $roots -notcontains $r.ToUpper()) { $roots += $r.ToUpper() } } catch { } }
    $out = @()
    foreach ($r in $roots) {
        try {
            $d = New-Object IO.DriveInfo $r
            if ($d.IsReady) { $out += [pscustomobject]@{ drive = $r.TrimEnd('\'); free = [int64]$d.AvailableFreeSpace; total = [int64]$d.TotalSize } }
        } catch { }
    }
    return ,$out
}

# The free space of each disk, one row a day (the last measurement of the day), kept for a year. Written by the
# agent and when the Statistics page opens.
function Save-DiskSnapshot {
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'disk_space'")) { return 0 }
    $n = 0
    foreach ($d in (Get-MediaDrives)) {
        Q ("REPLACE INTO kodi_shared.disk_space (day, drive, free_bytes, total_bytes) VALUES " +
           "(CURDATE(), '$(ConvertTo-SqlText $d.drive 8)', $($d.free), $($d.total))") | Out-Null
        $n++
    }
    if ($n) { Q "DELETE FROM kodi_shared.disk_space WHERE day < CURDATE() - INTERVAL 400 DAY" | Out-Null }
    return $n
}

# Least squares over (day, free bytes): how many bytes a day the free space goes down (negative: it grows).
function Get-DiskTrend($Points) {
    $n = $Points.Count
    if ($n -lt 2) { return $null }
    $sx = 0.0; $sy = 0.0; $sxx = 0.0; $sxy = 0.0
    foreach ($p in $Points) { $sx += $p[0]; $sy += $p[1]; $sxx += $p[0] * $p[0]; $sxy += $p[0] * $p[1] }
    $den = $n * $sxx - $sx * $sx
    if ($den -eq 0) { return $null }
    return -(($n * $sxy - $sx * $sy) / $den)
}

# Per disk: free and total space, and when it is full at the pace of the last 60 days (needs 7 days of measurements).
function Get-DiskForecast {
    $hasTable = $false
    try { $hasTable = (Save-DiskSnapshot) -gt 0 } catch { }
    $res = @()
    foreach ($d in (Get-MediaDrives)) {
        $pts = @(); $since = ''
        if ($hasTable) {
            foreach ($r in (Q ("SELECT DATEDIFF(day, CURDATE()), free_bytes, day FROM kodi_shared.disk_space " +
                               "WHERE drive = '$(ConvertTo-SqlText $d.drive 8)' AND day > CURDATE() - INTERVAL 60 DAY ORDER BY day"))) {
                $pts += ,@([double]$r[0], [double]$r[1])
                if (-not $since) { $since = $r[2] }
            }
        }
        $span = if ($pts.Count) { [int](-$pts[0][0]) } else { 0 }
        $perDay = $null; $fullIn = $null
        if ($pts.Count -ge 3 -and $span -ge 7) {
            $perDay = Get-DiskTrend $pts
            if ($perDay -gt 0) { $fullIn = [int][math]::Floor($d.free / $perDay) }
        }
        $res += [pscustomobject]@{ drive = $d.drive; free = $d.free; total = $d.total; since = $since; days = $span
                                   per_week = $(if ($null -ne $perDay) { [int64]($perDay * 7) } else { $null }); full_in_days = $fullIn }
    }
    return ,$res
}

# The last 7 days: added, watched and removed, hours watched, the show watched most and the change in free space.
function Get-WeekSummary([bool]$Details) {
    $w = "kind = 'watched' AND item NOT LIKE 'plugin://%'"
    $r = (Q ("SELECT IFNULL(SUM(kind = 'added' AND detail = 'movie'), 0), IFNULL(SUM(kind = 'added' AND detail = 'episode'), 0), " +
             "IFNULL(SUM($w AND detail = 'movie'), 0), IFNULL(SUM($w AND detail = 'episode'), 0), " +
             $(if ($Details) { "IFNULL(SUM(IF($w, runtime, 0)), 0) " } else { "0 " }) +
             "FROM kodi_shared.activity WHERE ts > NOW() - INTERVAL 7 DAY"))[0]
    $rm = (Q ("SELECT IFNULL(SUM(tbl = 'movie'), 0), IFNULL(SUM(tbl = 'episode'), 0) FROM kodi_shared.delete_log " +
              "WHERE blocked = 0 AND tbl IN ('movie', 'episode') AND ts > NOW() - INTERVAL 7 DAY"))[0]
    $top = $null
    try {
        $t = Q ("SELECT REGEXP_REPLACE(item, ' S[0-9]+E[0-9]+( - .*)?`$', ''), COUNT(*) FROM kodi_shared.activity " +
                "WHERE $w AND detail = 'episode' AND ts > NOW() - INTERVAL 7 DAY GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 1")
        if ($t) { $top = [pscustomobject]@{ show = $t[0][0]; episodes = [int]$t[0][1] } }
    } catch { }
    $space = $null
    try {
        if (Q "SHOW TABLES FROM kodi_shared LIKE 'disk_space'") {
            $s = Q ("SELECT SUM(n.free_bytes - o.free_bytes), DATEDIFF(CURDATE(), MIN(o.day)) FROM kodi_shared.disk_space n " +
                    "JOIN kodi_shared.disk_space o ON o.drive = n.drive AND o.day = (SELECT MIN(day) FROM kodi_shared.disk_space " +
                    "WHERE drive = n.drive AND day >= CURDATE() - INTERVAL 7 DAY) WHERE n.day = CURDATE()")
            if ($s -and "$($s[0][0])" -match '^-?\d+$') { $space = [pscustomobject]@{ change = [int64]$s[0][0]; days = [int]$s[0][1] } }
        }
    } catch { }
    return [ordered]@{ added_movies = [int]$r[0]; added_episodes = [int]$r[1]; watched_movies = [int]$r[2]; watched_episodes = [int]$r[3]
                       hours = [math]::Round([double]$r[4] / 3600, 1); removed_movies = [int]$rm[0]; removed_episodes = [int]$rm[1]
                       top_show = $top; space = $space }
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

# ---------------------------------------------------------------- which TV had each address (setup 1.5.88)
# The history and the removals record the address of the TV ("kodi@192.0.2.7"), not the TV. kodi_shared.client_addresses
# keeps which TV had each address and when, so old entries keep their TV's name after the router gives it another one.
function ConvertTo-When([string]$Text) {
    $d = [datetime]::MinValue
    $ok = [datetime]::TryParseExact($Text, [string[]]@('yyyy-MM-dd HH:mm:ss', 'yyyy-MM-dd HH:mm'), [Globalization.CultureInfo]::InvariantCulture,
                                    [Globalization.DateTimeStyles]::None, [ref]$d)
    if ($ok) { return $d } else { return $null }
}
# The address in a history entry; empty for the PC and for anything that is not a TV's account.
function Get-ClientIp([string]$Client) {
    if ($Client -match '^kodi@([0-9A-Fa-f:.]{3,45})$') { return $Matches[1] } else { return '' }
}

# address -> its periods, each with the TV and the name the TV has now (the last known one if it no longer checks in).
function Get-AddressBook {
    $book = @{}
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'client_addresses'")) { return $book }
    foreach ($r in (Q ("SELECT a.ip, a.device_id, DATE_FORMAT(a.first_seen, '%Y-%m-%d %H:%i:%s'), DATE_FORMAT(a.last_seen, '%Y-%m-%d %H:%i:%s'), " +
                       "IFNULL(NULLIF(c.name, ''), IFNULL(a.name, '')), a.source FROM kodi_shared.client_addresses a " +
                       "LEFT JOIN kodi_shared.clients c ON c.device_id = a.device_id ORDER BY a.last_seen"))) {
        $from = ConvertTo-When $r[2]; $to = ConvertTo-When $r[3]
        if ($null -eq $from -or $null -eq $to) { continue }
        if (-not $book.ContainsKey($r[0])) { $book[$r[0]] = New-Object System.Collections.ArrayList }
        [void]$book[$r[0]].Add([pscustomobject]@{ device = $r[1]; from = $from; to = $to; name = $r[4]; source = $r[5] })
    }
    return $book
}

# The TV that had this address at that time: the period it falls in, or else the nearest one. $null when unknown.
function Find-AddressTv($Book, [string]$Client, [string]$Ts) {
    $ip = Get-ClientIp $Client
    if (-not $ip -or -not $Book.ContainsKey($ip)) { return $null }
    $when = ConvertTo-When $Ts
    if ($null -eq $when) { return $null }
    $best = $null; $bestGap = 0
    foreach ($p in $Book[$ip]) {
        $gap = [math]::Max(0, [math]::Max(($p.from - $when).TotalSeconds, ($when - $p.to).TotalSeconds))
        if ($null -eq $best -or $gap -le $bestGap) { $best = $p; $bestGap = $gap }   # the latest period wins a tie
    }
    return $best
}

# Adds "tv" (the TV's name, or empty) to rows with "client" and "ts". Never stops the page: without it the address shows.
function Add-TvNames($Rows) {
    $book = @{}
    try { Update-ClientAddresses 5; $book = Get-AddressBook } catch { }
    foreach ($r in $Rows) {
        $p = Find-AddressTv $book $r.client $r.ts
        $r | Add-Member -NotePropertyName tv -NotePropertyValue $(if ($p) { $p.name } else { '' }) -Force
    }
}

# Records the address each TV checked in from. A TV back on an address that another one used meanwhile gets a new period.
# $EveryMinutes: skip when this process did it less than that long ago.
function Update-ClientAddresses([int]$EveryMinutes = 0) {
    if ($EveryMinutes -and $script:AddressesAt -and ((Get-Date) - $script:AddressesAt).TotalMinutes -lt $EveryMinutes) { return }
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'client_addresses'")) { return }
    $script:AddressesAt = Get-Date
    $book = Get-AddressBook
    foreach ($c in (Q ("SELECT device_id, IFNULL(name, ''), IFNULL(ip, ''), DATE_FORMAT(last_seen, '%Y-%m-%d %H:%i:%s') FROM kodi_shared.clients " +
                       "WHERE last_seen IS NOT NULL ORDER BY last_seen"))) {
        $seen = ConvertTo-When $c[3]
        if (-not (Get-ClientIp "kodi@$($c[2])") -or $null -eq $seen) { continue }
        $periods = @(if ($book.ContainsKey($c[2])) { $book[$c[2]] | Where-Object { $_.source -eq 'seen' } })
        $mine = $periods | Where-Object { $_.device -eq $c[0] } | Select-Object -Last 1
        if ($mine -and $seen -le $mine.to) { continue }
        $other = $mine -and @($periods | Where-Object { $_.device -ne $c[0] -and $_.to -gt $mine.to }).Count
        $from = if ($mine -and -not $other) { $mine.from } else { $seen }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        Q ("INSERT INTO kodi_shared.client_addresses (ip, device_id, first_seen, last_seen, name, source) VALUES " +
           "('$($c[2])', '$(ConvertTo-SqlText $c[0] 64)', '$($from.ToString('yyyy-MM-dd HH:mm:ss', $inv))', '$($c[3])', '$(ConvertTo-SqlText $c[1] 128)', 'seen') " +
           "ON DUPLICATE KEY UPDATE last_seen = VALUES(last_seen), name = VALUES(name), source = 'seen'") | Out-Null
    }
    Q "DELETE FROM kodi_shared.client_addresses WHERE last_seen < NOW() - INTERVAL 400 DAY" | Out-Null
}

# Addresses in the history that no TV has checked in from since the table exists, with when they were used and the TV
# chosen for them, if any.
function Get-OldAddresses {
    $out = @()
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'client_addresses'")) { return ,$out }
    $book = Get-AddressBook
    foreach ($r in (Q ("SELECT h.client, DATE_FORMAT(MIN(h.ts), '%Y-%m-%d %H:%i:%s'), DATE_FORMAT(MAX(h.ts), '%Y-%m-%d %H:%i:%s'), COUNT(*) FROM " +
                       "(SELECT client, ts FROM kodi_shared.activity UNION ALL SELECT client_host, ts FROM kodi_shared.delete_log) h " +
                       "WHERE h.client LIKE 'kodi@%' GROUP BY h.client ORDER BY MAX(h.ts) DESC"))) {
        $ip = Get-ClientIp $r[0]
        if (-not $ip) { continue }
        $periods = @(if ($book.ContainsKey($ip)) { $book[$ip] })
        if (@($periods | Where-Object { $_.source -ne 'manual' }).Count) { continue }
        $out += [pscustomobject]@{ ip = $ip; first = $r[1]; last = $r[2]; count = [int]$r[3]; device = $(if ($periods.Count) { $periods[0].device } else { '' }) }
    }
    return ,$out
}

# Saves the TV chosen for old addresses ("" = not known, which undoes it). The history itself is not changed.
function Set-AddressTv($Items) {
    $old = Get-OldAddresses
    $todo = @()
    foreach ($i in $Items) {
        $a = $old | Where-Object { $_.ip -eq [string]$i.ip } | Select-Object -First 1
        if (-not $a) { throw 'That address is no longer in the list. Open Statistics again.' }
        $device = [string]$i.device; $name = ''
        if ($device) {
            $tv = $null
            foreach ($c in (Q "SELECT device_id, IFNULL(name, '') FROM kodi_shared.clients")) { if ($c[0] -eq $device) { $tv = $c } }
            if (-not $tv) { throw 'That TV is no longer registered.' }
            $name = $tv[1]
        }
        $todo += [pscustomobject]@{ a = $a; device = $device; name = $name }
    }
    foreach ($t in $todo) {
        $del = "DELETE FROM kodi_shared.client_addresses WHERE ip = '$($t.a.ip)' AND source = 'manual'"
        if ($t.device) {
            # One call, so a failure cannot leave the address without its TV.
            Q ("START TRANSACTION; $del; INSERT INTO kodi_shared.client_addresses (ip, device_id, first_seen, last_seen, name, source) VALUES " +
               "('$($t.a.ip)', '$(ConvertTo-SqlText $t.device 64)', '$($t.a.first)', '$($t.a.last)', '$(ConvertTo-SqlText $t.name 128)', 'manual'); COMMIT") | Out-Null
        } else { Q $del | Out-Null }
        Add-Activity $bin $cnf 'setting' $(if ($t.device) { "Old address $($t.a.ip) belongs to $($t.name)" } else { "Old address $($t.a.ip) has no TV" }) 'PC dashboard'
    }
    return 'Saved. The history now shows the TV.'
}

# What each TV watched in the last year, by TV and not by address: a TV that changed address is one line.
function Get-WatchedByTv([string]$Where) {
    $rows = Rows ("SELECT client, DATE_FORMAT(ts, '%Y-%m-%d %H:00') AS h, SUM(detail = 'movie'), SUM(detail = 'episode') FROM kodi_shared.activity " +
                  "WHERE $Where AND ts > NOW() - INTERVAL 365 DAY GROUP BY client, h") @('client', 'ts', 'movies', 'episodes')
    $book = @{}
    try { Update-ClientAddresses 5; $book = Get-AddressBook } catch { }
    $sum = [ordered]@{}
    foreach ($r in $rows) {
        $p = Find-AddressTv $book $r.client $r.ts
        $key = if ($p) { "tv:$($p.device)" } else { "$($r.client)" }
        if (-not $sum.Contains($key)) { $sum[$key] = [pscustomobject]@{ client = $r.client; tv = $(if ($p) { $p.name } else { '' }); movies = 0; episodes = 0 } }
        $sum[$key].movies += [int]$r.movies; $sum[$key].episodes += [int]$r.episodes
    }
    return ,@($sum.Values | Sort-Object { $_.movies + $_.episodes } -Descending)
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

# ---------------------------------------------------------------- slow query log (diagnostics, setup 1.5.37 to 1.5.41)
# The diagnostics turned on MariaDB's slow query log for a set time (kodi_shared.meta 'slowlog_until') and kept the
# settings it had before in 'slowlog_prev' (as on/seconds/output). The diagnostics are gone; the agent still calls
# Update-SlowLog so a log left on is put back as it was when the time is up. Nothing turns it on any more.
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
        week = [ordered]@{ added_movies = 3; added_episodes = 11; watched_movies = 2; watched_episodes = 9; hours = 11.5; removed_movies = 1; removed_episodes = 6
                           top_show = [pscustomobject]@{ show = 'Reacher'; episodes = 4 }; space = [pscustomobject]@{ change = -48318382080; days = 7 } }
        disks = @([pscustomobject]@{ drive = 'G:'; free = 412316860416; total = 4000787030016; since = '2026-10-08'; days = 60; per_week = 21474836480; full_in_days = 134 },
                  [pscustomobject]@{ drive = 'H:'; free = 1610612736000; total = 2000398934016; since = '2026-12-04'; days = 3; per_week = $null; full_in_days = $null })
        added = @($months | ForEach-Object { $i++; [pscustomobject]@{ month = $_; movies = [string](($i * 3) % 7 + 1); episodes = [string](($i * 5) % 11 + 2) } })
        watched = @($months | ForEach-Object { $i++; [pscustomobject]@{ month = $_; movies = [string](($i * 2) % 5); episodes = [string](($i * 7) % 13) } })
        by_tv = @([pscustomobject]@{ client = 'kodi@192.168.1.216'; movies = '9'; episodes = '31' }, [pscustomobject]@{ client = 'kodi@192.168.1.212'; movies = '4'; episodes = '12' },
                  [pscustomobject]@{ client = 'kodi@192.168.1.230'; movies = '2'; episodes = '5' })
        old_addresses = @([pscustomobject]@{ ip = '192.168.1.230'; first = '2026-10-02 21:14:00'; last = '2026-11-09 23:02:00'; count = 46; device = '' })
        tvs = @([pscustomobject]@{ device = 'demo-1'; name = 'KODI SALA'; ip = '192.168.1.216' }, [pscustomobject]@{ device = 'demo-2'; name = 'KODI PAIS'; ip = '192.168.1.212' })
        genres = [pscustomobject]@{
            shows = @(@(@('Drama', 4), @('Crime', 2), @('Mystery', 2), @('Action', 1), @('Comedy', 1), @('Horror', 1), @('Science Fiction', 1)) | ForEach-Object { [pscustomobject]@{ genre = $_[0]; count = $_[1] } })
            movies = @(@(@('Thriller', 3), @('Comedy', 2), @('Drama', 2), @('Horror', 2), @('Science Fiction', 2), @('Crime', 1)) | ForEach-Object { [pscustomobject]@{ genre = $_[0]; count = $_[1] } }) }
        waiting = @([pscustomobject]@{ title = 'The Ugly Stepsister'; year = '2025'; added = '2025-05-23'; days = '190'; id = '3'; poster = '/logo.png'; fanart = $null },
                    [pscustomobject]@{ title = 'The Secret Agent'; year = '2025'; added = '2026-03-27'; days = '247'; id = '5'; poster = $null; fanart = $null }) }
}

function Get-DemoCleanup {
    return @([pscustomobject]@{ key = 'movie:3'; kind = 'movie'; title = 'Mickey 17 (2025)'; last = '2026-06-02'; days = 180; size = 15032385536; exists = $true; where = 'G:\MEDIA\MOVIES\Mickey 17 (2025)' },
             [pscustomobject]@{ key = 'movie:7'; kind = 'movie'; title = 'The Martian (2015)'; last = '2026-04-11'; days = 232; size = 9663676416; exists = $true; where = 'G:\MEDIA\MOVIES\The Martian (2015)' },
             [pscustomobject]@{ key = 'tvshow:5'; kind = 'tvshow'; title = 'Black Doves (all 12 episodes watched)'; last = '2026-02-20'; days = 282; size = 21474836480; exists = $true; where = 'G:\MEDIA\SERIES\Black Doves' })
}

function Get-DemoHealth {
    return [ordered]@{ available = $true; checked = (Get-Date -Format 'yyyy-MM-dd HH:mm'); files = 59; unmapped = 0; shares = @('G:\MEDIA')
        missing = @([pscustomobject]@{ kind = 'movie'; title = 'Primetime (2026)'; path = 'G:\MEDIA\MOVIES\Primetime (2026)\Primetime (2026) WEBDL-2160p.mp4' })
        duplicates = @([pscustomobject]@{ title = 'Crime 101 (2026)'; count = '2'; files = 'Crime 101 (2026) 1080p.mkv | Crime 101 (2026) 2160p.mkv' })
        no_subtitles = @([pscustomobject]@{ title = 'Tuner (2026)'; path = 'G:\MEDIA\MOVIES\Tuner (2026)\Tuner (2026).mkv' })
        not_in_library = @([pscustomobject]@{ path = 'G:\MEDIA\MOVIES\Sinners 2025\Sinners.2025.2160p.mkv'; size = 18253611008; modified = '2026-11-27' }) }
}

# Movies downloaded in the last $Days days:
# - what entered the library, from kodi_shared.activity (written by the TVs' triggers when Kodi adds a title): it
#   survives the movie being removed from Radarr, and from the library after it is watched;
# - new video files in the library folders that Kodi has not added yet (no TV has run the library update since).
# Poster, quality and size come from the library while the movie is there; the poster afterwards from art_cache.
function Get-AddedMovies([int]$Days) {
    $db = Get-VideoDb
    $shares = Get-Shares
    $lib = @{}; $known = @{}
    if ($db) {
        # Keep the poster cache up to date first, so a movie removed soon after it arrives still has its poster.
        if (-not $ReadOnlyServer) { try { Update-ArtCache } catch { } }
        $name = "CONCAT_WS(' ', m.c00, CONCAT('(', NULLIF(LEFT(m.premiered, 4), ''), ')'))"
        foreach ($r in (Q ("SELECT $name, m.strPath, m.strFileName, " +
                           "IFNULL((SELECT a.url FROM $db.art a WHERE a.media_id = m.idMovie AND a.media_type = 'movie' AND a.type = 'poster' LIMIT 1), ''), " +
                           "IFNULL((SELECT MAX(s.iVideoHeight) FROM $db.streamdetails s WHERE s.idFile = m.idFile AND s.iStreamType = 0), 0) " +
                           "FROM $db.movie_view m"))) {
            if (-not $r) { continue }
            $lib["$($r[0])"] = $r
            $f = ConvertTo-LocalPath ("$($r[1])" + "$($r[2])") $shares
            if ($f) { $known[$f.ToLower()] = $true }
        }
        foreach ($r in (Q "SELECT strPath, strFileName FROM $db.episode_view")) {
            if ($r) { $f = ConvertTo-LocalPath ("$($r[0])" + "$($r[1])") $shares; if ($f) { $known[$f.ToLower()] = $true } }
        }
    }
    $cached = @{}
    try {
        foreach ($r in (Q "SELECT title, poster FROM kodi_shared.art_cache WHERE kind = 'movie' AND IFNULL(poster, '') <> ''")) {
            if ($r -and "$($r[1])" -ne 'NULL') { $cached["$($r[0])"] = "$($r[1])" }
        }
    } catch { }
    # When each movie was last watched (the history keeps it after the movie is removed from the library).
    $watched = @{}
    try {
        foreach ($r in (Q ("SELECT item, DATE_FORMAT(MAX(ts), '%Y-%m-%d') FROM kodi_shared.activity WHERE kind = 'watched' AND detail = 'movie' " +
                           "AND IFNULL(item, '') <> '' GROUP BY item"))) { if ($r) { $watched["$($r[0])"] = "$($r[1])" } }
    } catch { }
    $out = New-Object System.Collections.ArrayList
    foreach ($r in (Q ("SELECT DATE_FORMAT(MAX(ts), '%Y-%m-%d %H:%i'), item FROM kodi_shared.activity WHERE kind = 'added' AND detail = 'movie' " +
                       "AND IFNULL(item, '') <> '' AND ts > NOW() - INTERVAL $Days DAY GROUP BY item, DATE(ts) ORDER BY 1 DESC LIMIT 500"))) {
        if (-not $r) { continue }
        $m = $lib["$($r[1])"]; $size = 0L; $poster = $null; $quality = ''
        if ($m) {
            try {
                $f = ConvertTo-LocalPath ("$($m[1])" + "$($m[2])") $shares
                if ($f -and (Test-Path -LiteralPath $f -PathType Leaf)) { $size = (Get-Item -LiteralPath $f).Length }
            } catch { }
            if ("$($m[3])" -and "$($m[3])" -ne 'NULL') { $poster = Convert-ArtUrl "$($m[3])" 'w92' }
            $h = 0
            if ([int]::TryParse("$($m[4])", [ref]$h) -and $h -gt 0) { $quality = if ($h -ge 1600) { '2160p' } elseif ($h -ge 900) { '1080p' } elseif ($h -ge 600) { '720p' } else { "$($h)p" } }
        }
        if (-not $poster -and $cached.ContainsKey("$($r[1])")) { $poster = Convert-ArtUrl $cached["$($r[1])"] 'w92' }
        [void]$out.Add([pscustomobject]@{ date = "$($r[0])"; kind = 'movie'; title = "$($r[1])"
            sub = $(if ($m) { 'Movie' } elseif ($watched.ContainsKey("$($r[1])")) { "Movie - watched $($watched["$($r[1])"]), no longer in the library" } else { 'Movie - no longer in the library' })
            quality = $quality; size = $size
            ok = $true; reason = ''; release = ''; poster = $poster })
    }
    # New files Kodi has not added yet. Only folders changed in the period are read (one or two levels below each
    # library folder: G:\MEDIA\MOVIES\Title (Year)\ or G:\MEDIA\Title (Year)\), so this stays quick.
    $cut = (Get-Date).AddDays(-$Days)
    foreach ($s in $shares) {
        if (-not (Test-Path -LiteralPath $s)) { continue }
        $dirs = @(Get-ChildItem -LiteralPath $s -Directory -ErrorAction SilentlyContinue)
        $dirs += @($dirs | Where-Object { $_.LastWriteTime -ge $cut } | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue })
        foreach ($d in ($dirs | Where-Object { $_.LastWriteTime -ge $cut -or $_.CreationTime -ge $cut })) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -File -ErrorAction SilentlyContinue)) {
                $t = if ($f.CreationTime -gt $f.LastWriteTime) { $f.CreationTime } else { $f.LastWriteTime }
                if ($t -lt $cut -or -not (Test-IsVideo $f) -or $known[$f.FullName.ToLower()]) { continue }
                if ($f.Name -match '(?i)S\d{1,2}E\d{1,3}' -or $d.Name -match '(?i)^(season|specials|extras|featurettes|trailers|samples?)\b') { continue }
                $title = if ($d.FullName -ne $s) { $d.Name } else { [IO.Path]::GetFileNameWithoutExtension($f.Name) }
                $quality = if ($f.Name -match '(?i)\b(2160p|4k|uhd)\b') { '2160p' } elseif ($f.Name -match '(?i)\b1080p\b') { '1080p' } elseif ($f.Name -match '(?i)\b720p\b') { '720p' } else { '' }
                $poster = $null; if ($cached.ContainsKey($title)) { $poster = Convert-ArtUrl $cached[$title] 'w92' }
                [void]$out.Add([pscustomobject]@{ date = $t.ToString('yyyy-MM-dd HH:mm'); kind = 'movie'; title = $title
                    sub = 'Movie - not in the library yet (added at the next library update on a TV)'; quality = $quality; size = $f.Length
                    ok = $true; reason = ''; release = $f.Name; poster = $poster })
            }
        }
    }
    # Posters still missing (removed before the poster cache saw them, or not in the library yet): ask TMDB by title
    # and year, at most 15 a time so the page stays quick, and keep them in art_cache so it is asked only once.
    if ("$((Get-DashConfig).tmdb.key)") {
        $n = 0
        foreach ($it in $out) {
            if ($it.poster -or $n -ge 15) { continue }
            $n++
            $t = $it.title -replace '[\._]', ' '; $y = ''
            if ($t -match '^(.+?)\s*\(?((?:19|20)\d{2})\)?(\s|$)') { $t = $Matches[1].Trim(); $y = $Matches[2] }
            try {
                $found = Invoke-Tmdb ("/search/movie?query=$([uri]::EscapeDataString($t))" + $(if ($y) { "&year=$y" } else { '' }))
                $hit = @($found.results) | Where-Object { "$($_.poster_path)" -match '^/[\w\-]+\.(jpg|png)$' } | Select-Object -First 1
                if (-not $hit) { continue }
                $url = "https://image.tmdb.org/t/p/original$($hit.poster_path)"
                $it.poster = Convert-ArtUrl $url 'w92'
                if (-not $ReadOnlyServer) {
                    $k = $it.title.Replace('\', '\\').Replace("'", "''")
                    Q ("INSERT INTO kodi_shared.art_cache (title, kind, poster, seen) VALUES (LEFT('$k', 255), 'movie', '$url', NOW()) " +
                       "ON DUPLICATE KEY UPDATE poster = IF(IFNULL(poster, '') = '', VALUES(poster), poster)") | Out-Null
                }
            } catch { }
        }
    }
    return $out.ToArray()    # one item each (the caller collects them with @())
}

# Download history: the movies that entered the library (our own record: Radarr forgets a movie once it is removed
# from it), the episodes Sonarr imported (its own history, size from the matching "grabbed" event) and the downloads
# that failed in Radarr or Sonarr.
function Get-ArrHistory([int]$Days = 30) {
    $cfg = Get-DashConfig
    $since = (Get-Date).AddDays(-$Days).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $res = [ordered]@{ radarr = [ordered]@{ configured = [bool]($cfg.radarr.url) }; sonarr = [ordered]@{ configured = [bool]($cfg.sonarr.url) }; items = @() }
    $items = New-Object System.Collections.ArrayList
    foreach ($svc in @('radarr', 'sonarr')) {
        if (-not $res.$svc.configured) { continue }
        try {
            if ($svc -eq 'radarr') {
                # Movies are removed from Radarr once downloaded, and Radarr then deletes their history: the movies
                # downloaded come from our own record of what entered the library (Get-AddedMovies, below). Radarr is
                # asked only for failed downloads (they stay while the movie is still wanted). 1.5.51-1.5.53 read
                # Radarr's history for the movies and showed none.
                $cut = (Get-Date).AddDays(-$Days)
                $page = Invoke-Arr 'radarr' '/api/v3/history?page=1&pageSize=1000&sortKey=date&sortDirection=descending&eventType=4' -TimeoutSec 30
                $recs = @(@($page.records) | Where-Object { $_ -and $_.eventType -eq 'downloadFailed' -and $_.date -and ([datetime]$_.date) -ge $cut })
                $movies = @{}
                if ($recs) { foreach ($m in @(Invoke-Arr 'radarr' '/api/v3/movie' -TimeoutSec 30)) { if ($m) { $movies["$($m.id)"] = $m } } }
                foreach ($r in $recs) { if (-not $r.movie -and $movies.ContainsKey("$($r.movieId)")) { $r | Add-Member -NotePropertyName movie -NotePropertyValue $movies["$($r.movieId)"] -Force } }
            } else {
                $recs = @(Invoke-Arr $svc "/api/v3/history/since?date=$since&includeSeries=true&includeEpisode=true" -TimeoutSec 20)
            }
            $sizes = @{}
            foreach ($r in $recs) { if ($r -and $r.eventType -eq 'grabbed' -and $r.downloadId -and $r.data.size) { $sizes["$($r.downloadId)"] = [long]$r.data.size } }
            foreach ($r in $recs) {
                if (-not $r -or $r.eventType -notin @('downloadFolderImported', 'downloadFailed')) { continue }
                if ($svc -eq 'radarr') {
                    $title = if ($r.movie) { "$($r.movie.title) ($($r.movie.year))" } else { "$($r.sourceTitle)" }; $sub = ''
                    $poster = if ($r.movie) { Get-ArrPoster $r.movie.images } else { $null }
                } else {
                    $title = if ($r.series) { "$($r.series.title)" } else { "$($r.sourceTitle)" }
                    $sub = if ($r.episode) { 'S{0:00}E{1:00} - {2}' -f $r.episode.seasonNumber, $r.episode.episodeNumber, $r.episode.title } else { '' }
                    $poster = if ($r.series) { Get-ArrPoster $r.series.images } else { $null }
                }
                $size = 0L; if ($r.downloadId -and $sizes.ContainsKey("$($r.downloadId)")) { $size = $sizes["$($r.downloadId)"] }
                [void]$items.Add([pscustomobject]@{
                    date = ([datetime]$r.date).ToString('yyyy-MM-dd HH:mm'); kind = $(if ($svc -eq 'radarr') { 'movie' } else { 'episode' })
                    title = $title; sub = $sub; quality = "$($r.quality.quality.name)"; size = $size
                    ok = ($r.eventType -eq 'downloadFolderImported'); reason = "$($r.data.message)"; release = "$($r.sourceTitle)"; poster = $poster })
            }
        } catch { $res.$svc.error = $_.Exception.Message; if (Get-Command Write-DashLog -ErrorAction SilentlyContinue) { Write-DashLog "Download history from ${svc}: $($_.Exception.Message)" } }
    }
    try { foreach ($m in @(Get-AddedMovies $Days)) { if ($m) { [void]$items.Add($m) } } }
    catch { $res.library_error = $_.Exception.Message; if (Get-Command Write-DashLog -ErrorAction SilentlyContinue) { Write-DashLog "Download history from the library: $($_.Exception.Message)" } }
    $res.items = @($items | Sort-Object date -Descending | Select-Object -First 500)
    return $res
}
function Get-DemoArrHistory([int]$Days = 30) {
    $d = { param($n, $h) (Get-Date).Date.AddDays(-$n).AddHours($h).ToString('yyyy-MM-dd HH:mm') }
    $all = @(
        [pscustomobject]@{ date = (& $d 0 9); kind = 'episode'; title = 'Reacher'; sub = 'S03E02 - Truckin'''; quality = 'WEBDL-1080p'; size = 2147483648; ok = $true; reason = ''; release = 'Reacher.S03E02.1080p.WEB'; poster = $null }
        [pscustomobject]@{ date = (& $d 1 22); kind = 'movie'; title = 'Sinners (2025)'; sub = ''; quality = 'Bluray-1080p'; size = 12253611008; ok = $true; reason = ''; release = 'Sinners.2025.1080p.BluRay'; poster = $null }
        [pscustomobject]@{ date = (& $d 2 3); kind = 'movie'; title = 'Bugonia (2025)'; sub = ''; quality = 'WEBDL-2160p'; size = 0; ok = $false; reason = 'Download client removed the download'; release = 'Bugonia.2025.2160p.WEB'; poster = $null }
        [pscustomobject]@{ date = (& $d 4 20); kind = 'episode'; title = 'Slow Horses'; sub = 'S05E01 - Missing'; quality = 'WEBDL-1080p'; size = 1610612736; ok = $true; reason = ''; release = 'Slow.Horses.S05E01.1080p.WEB'; poster = $null }
        [pscustomobject]@{ date = (& $d 12 14); kind = 'movie'; title = 'The Accountant 2 (2025)'; sub = ''; quality = 'WEBDL-1080p'; size = 6442450944; ok = $true; reason = ''; release = 'The.Accountant.2.2025.1080p.WEB'; poster = $null }
        [pscustomobject]@{ date = (& $d 45 10); kind = 'episode'; title = 'The Last of Us'; sub = 'S02E07 - Convergence'; quality = 'WEBDL-1080p'; size = 3221225472; ok = $true; reason = ''; release = 'The.Last.of.Us.S02E07.1080p.WEB'; poster = $null })
    $cut = (Get-Date).AddDays(-$Days).ToString('yyyy-MM-dd HH:mm')
    return [ordered]@{ radarr = [ordered]@{ configured = $true }; sonarr = [ordered]@{ configured = $true }; items = @($all | Where-Object { $_.date -ge $cut }) }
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
