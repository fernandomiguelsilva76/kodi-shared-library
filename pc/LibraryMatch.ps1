# "Fix match" for TV shows: choose the right series and the episode order that fits the files.
# Dot-sourced by Start-KodiDashboard.ps1 (needs Q, Rows, Get-VideoDb, $bin, $cnf, DashboardFeatures.ps1 and
# LibraryMedia.ps1). The PC only writes the show's tvshow.nfo (a TMDB address) and leaves a request in
# kodi_shared.match_requests: a TV has Kodi read the show again. Nothing is deleted from Kodi by the PC, and no
# video file is renamed.

$script:MatchAddon = '1.5.84'      # first TV add-on that carries out the requests
$script:MatchScraper = 'metadata.tvshows.themoviedb.org.python'   # Kodi's "TMDb TV Shows", which reads the address
$script:MatchMaxGroups = 12        # episode orders of one series that are read from TMDB

# ---------------------------------------------------------------- files
# Season and episode numbers in a file name, as Kodi reads them: S01E02, S01E02E03, 1x02.
function Get-EpisodeNumbers([string]$Name) {
    $season = $null; $eps = @()
    if ($Name -match '(?i)(?:^|[^a-z0-9])s(\d{1,4})[ ._x-]*e(\d{1,4})((?:[-_ ]*[ex]\d{1,4})*)') {
        $season = [int]$Matches[1]; $eps = @([int]$Matches[2]); $more = $Matches[3]
        foreach ($m in [regex]::Matches($more, '\d+')) { $eps += [int]$m.Value }
    } elseif ($Name -match '(?i)(?:^|[ ._\[(-])(\d{1,2})x(\d{1,3})(?!\d)') {
        $season = [int]$Matches[1]; $eps = @([int]$Matches[2])
    }
    return ,@($eps | ForEach-Object { [pscustomobject]@{ season = $season; episode = $_ } })
}

function Format-Episode([int]$Season, [int]$Episode) { return 'S{0:00}E{1:00}' -f $Season, $Episode }

function Get-ShowFiles([string]$Dir) {
    $out = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { Test-IsVideo $_ } | Sort-Object FullName)) {
        $out += [pscustomobject]@{ name = $f.Name; numbers = (Get-EpisodeNumbers $f.BaseName)
                                   nfo = (Test-Path -LiteralPath ([IO.Path]::ChangeExtension($f.FullName, '.nfo'))) }
    }
    return ,$out
}

# ---------------------------------------------------------------- tvshow.nfo
function Get-MatchUrl([string]$Tmdb, [string]$Group) {
    # Nothing may follow the group: Kodi's scraper takes the rest of the line as its id.
    return "https://www.themoviedb.org/tv/$Tmdb" + $(if ($Group) { "/episode_group/$Group" } else { '' })
}

# What a tvshow.nfo says: ours (only a TMDB address), another program's, or none.
function Read-MatchNfo([string]$Dir) {
    $file = Join-Path $Dir 'tvshow.nfo'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return [pscustomobject]@{ exists = $false; ours = $false; tmdb = ''; group = '' } }
    $text = [IO.File]::ReadAllText($file).Trim()
    if ($text -match '^https://www\.themoviedb\.org/tv/(\d+)(?:/episode_group/([0-9a-f]{24}))?$') {
        return [pscustomobject]@{ exists = $true; ours = $true; tmdb = $Matches[1]; group = "$($Matches[2])" }
    }
    return [pscustomobject]@{ exists = $true; ours = $false; tmdb = ''; group = '' }
}

# Writes the address. A tvshow.nfo made by another program is kept beside it, once. Returns a block that puts
# everything back as it was, for when the request cannot be left.
function Write-MatchNfo([string]$Dir, [string]$Url) {
    $file = Join-Path $Dir 'tvshow.nfo'; $kept = Join-Path $Dir 'tvshow.nfo.before-fix-match'
    $before = $null
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $before = [IO.File]::ReadAllBytes($file)
        if (-not (Read-MatchNfo $Dir).ours -and -not (Test-Path -LiteralPath $kept)) { [IO.File]::WriteAllBytes($kept, $before) }
    }
    $tmpFile = Join-Path $Dir ('tvshow.nfo.' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.tmp')
    try {
        [IO.File]::WriteAllText($tmpFile, $Url, (New-Object Text.UTF8Encoding $false))
        if ($null -ne $before) { [IO.File]::Replace($tmpFile, $file, [NullString]::Value) } else { [IO.File]::Move($tmpFile, $file) }
    } finally { if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force } }
    return { if ($null -ne $before) { [IO.File]::WriteAllBytes($file, $before) } else { Remove-Item -LiteralPath $file -Force } }.GetNewClosure()
}

# ---------------------------------------------------------------- the show in the library
# Throws, in plain words, when the show cannot be fixed from here.
function Get-MatchShow([int]$Id) {
    $db = Get-VideoDb
    if (-not $db) { throw 'No library database yet' }
    if (-not (Q "SHOW TABLES FROM kodi_shared LIKE 'match_requests'")) { throw 'Run the latest KodiSharedLibrary-Setup on this PC first.' }
    $s = Rows ("SELECT IFNULL(v.c00, ''), IFNULL(v.strPath, ''), IFNULL(v.totalCount, 0), " +
               "(SELECT COUNT(*) FROM $db.tvshowlinkpath l WHERE l.idShow = v.idShow), " +
               "IFNULL((SELECT u.value FROM $db.uniqueid u WHERE u.media_type = 'tvshow' AND u.media_id = v.idShow AND u.type = 'tmdb' LIMIT 1), ''), " +
               "IFNULL((SELECT p.strScraper FROM $db.path p WHERE p.strContent = 'tvshows' AND IFNULL(p.strScraper, '') <> '' " +
               "AND LEFT(v.strPath, CHAR_LENGTH(p.strPath)) = p.strPath ORDER BY CHAR_LENGTH(p.strPath) DESC LIMIT 1), '') " +
               "FROM $db.tvshow_view v WHERE v.idShow = $Id LIMIT 1") @('title', 'path', 'episodes', 'folders', 'tmdb', 'scraper')
    if (-not $s) { throw 'This TV show is no longer in the library' }
    $s = $s[0]
    if ((Int $s.folders) -gt 1) { throw "Kodi joined $($s.folders) folders in this show. Fixing a show with more than one folder is not possible here yet." }
    if ($s.scraper -and $s.scraper -ne $script:MatchScraper) { throw "The TVs identify TV shows with '$($s.scraper)'. Fix match only works with Kodi's `"TMDb TV Shows`"." }
    $shares = @(Get-Shares)
    $dir = ConvertTo-LocalPath $s.path $shares
    $full = $null
    if ($dir) { try { $full = [IO.Path]::GetFullPath($dir).TrimEnd('\') } catch { } }
    $inside = $full -and ($shares | Where-Object { $full.StartsWith([IO.Path]::GetFullPath($_).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) })
    if (-not $inside -or -not (Test-Path -LiteralPath $full -PathType Container)) { throw "The folder of this show was not found on this PC: $($s.path)" }
    return [pscustomobject]@{ db = $db; id = $Id; title = $s.title; dir = $full; episodes = (Int $s.episodes); tmdb = "$($s.tmdb)" }
}

# Kodi removes the show's episodes and adds them again, so the mass-delete safeguard counts them.
function Test-MatchTooBig([int]$Episodes) {
    $r = Q ("SELECT g.max_deletes, IFNULL((SELECT o.allow_until > NOW() FROM kodi_shared.guard_override o WHERE o.id = 1), 0) " +
            "FROM kodi_shared.guard_config g WHERE g.tbl = 'episode'")
    if (-not $r) { return $false }
    return ([int]$r[0][1] -ne 1 -and $Episodes -gt [int]$r[0][0])
}

function Get-LastMatchRequest([string]$Where) {
    $r = Rows ("SELECT id, status, IFNULL(result, ''), IFNULL(run_by, ''), IFNULL(new_show_id, ''), TIMESTAMPDIFF(MINUTE, requested_at, NOW()) " +
               "FROM kodi_shared.match_requests WHERE $Where ORDER BY id DESC LIMIT 1") @('id', 'status', 'result', 'by', 'new_id', 'mins')
    if ($r) { return $r[0] }
    return $null
}

# Which TV can do it: one with Kodi open and the add-on that knows how.
function Get-MatchTvs {
    $on = @(); $ready = 0
    foreach ($r in (Q "SELECT IFNULL(name, ''), IFNULL(addon_version, ''), IF(last_seen > NOW() - INTERVAL 12 MINUTE, 1, 0) FROM kodi_shared.clients WHERE last_seen > NOW() - INTERVAL 60 DAY")) {
        if (-not (Test-NewerVersion $script:MatchAddon $r[1]) -and $r[1]) { $ready++; if ($r[2] -eq '1') { $on += $r[0] } }
    }
    $message = if ($on.Count) { '' } elseif ($ready) { 'No TV has Kodi open now: it is done when one is.' }
               else { "No TV has the add-on $($script:MatchAddon) yet: it is done after one updates." }
    return [ordered]@{ on = @($on); message = $message }
}

function Get-MatchInfo([int]$Id) {
    $show = Get-MatchShow $Id
    $files = Get-ShowFiles $show.dir
    $nfo = Read-MatchNfo $show.dir
    $notes = @()
    if ($nfo.exists -and -not $nfo.ours) { $notes += 'This folder already has a tvshow.nfo made by another program. It is kept as tvshow.nfo.before-fix-match; if Sonarr writes these files (Settings > Metadata), it can replace the fix.' }
    $own = @($files | Where-Object { $_.nfo }).Count
    if ($own) { $notes += "$own episode file(s) have their own .nfo: Kodi keeps the titles written there." }
    return [ordered]@{
        id = $Id; title = $show.title; tmdb = $(if ($nfo.tmdb) { $nfo.tmdb } else { $show.tmdb }); group = $nfo.group
        folder = (Split-Path $show.dir -Leaf); files = $files.Count; episodes = $show.episodes; notes = @($notes)
        too_big = (Test-MatchTooBig $show.episodes); has_key = [bool](Get-DashConfig).tmdb.key; tvs = (Get-MatchTvs)
        request = (Get-LastMatchRequest "path = (SELECT v.strPath FROM $($show.db).tvshow_view v WHERE v.idShow = $Id LIMIT 1)")
    }
}

# ---------------------------------------------------------------- TMDB
function Find-MatchSeries([string]$Text) {
    $Text = "$Text".Trim()
    if (-not $Text) { return ,@() }
    $year = ''
    if ($Text -match '^(.+?)\s*\((\d{4})\)$') { $Text = $Matches[1]; $year = "&first_air_date_year=$($Matches[2])" }
    if (-not (Get-DashConfig).tmdb.key) { throw 'Add your TMDB key in Settings (TMDB and ratings) first.' }
    $r = Invoke-Tmdb "/search/tv?query=$([uri]::EscapeDataString($Text))$year"
    return ,@(@($r.results) | Where-Object { $_ } | Select-Object -First 12 | ForEach-Object { ConvertTo-MatchSeries $_ })
}

function ConvertTo-MatchSeries($T) {
    $date = "$($T.first_air_date)"
    return [pscustomobject]@{ tmdb = "$($T.id)"; title = "$($T.name)"; original = $(if ($T.original_name -ne $T.name) { "$($T.original_name)" } else { '' })
        year = $(if ($date.Length -ge 4) { $date.Substring(0, 4) } else { '' }); plot = "$($T.overview)"
        poster = $(if ($T.poster_path) { "https://image.tmdb.org/t/p/w154$($T.poster_path)" } else { $null }) }
}

# One episode order against the files. $Titles: 'S01E02' -> title. A file counts when all its episodes exist.
function New-MatchOrder([string]$Group, [string]$Name, [int]$Seasons, [int]$Episodes, [hashtable]$Titles, $Files) {
    $rows = @(); $matched = 0
    foreach ($f in $Files) {
        $codes = @($f.numbers | ForEach-Object { Format-Episode $_.season $_.episode })
        $found = @($codes | Where-Object { $Titles.ContainsKey($_) })
        $ok = [bool]($codes.Count -and $found.Count -eq $codes.Count)
        if ($ok) { $matched++ }
        $rows += [pscustomobject]@{ file = $f.name; code = ($codes -join ' + '); ok = $ok; title = (@($found | ForEach-Object { $Titles[$_] }) -join ' + ') }
    }
    return [pscustomobject]@{ group = $Group; name = $Name; seasons = $Seasons; episodes = $Episodes; matched = $matched; total = @($Files).Count; rows = @($rows) }
}

# TMDB's own seasons, and the other orders it has for the series (absolute, DVD, production...), best fit first.
function Get-SeriesOrders([string]$Tmdb, $Files) {
    if ($Tmdb -notmatch '^\d{1,10}$') { throw 'Unknown series' }
    if (-not (Get-DashConfig).tmdb.key) { throw 'Add your TMDB key in Settings (TMDB and ratings) first.' }
    $wanted = @($Files | ForEach-Object { $_.numbers } | ForEach-Object { $_.season } | Sort-Object -Unique)
    $titles = @{}; $tv = $null
    for ($i = 0; $i -eq 0 -or $i -lt $wanted.Count; $i += 19) {       # TMDB takes at most 20 parts in one request
        $part = @($wanted | Select-Object -Skip $i -First 19 | ForEach-Object { "season/$_" })
        $d = Invoke-Tmdb ("/tv/$Tmdb" + $(if ($part.Count) { '?append_to_response=' + ($part -join ',') } else { '' }))
        if (-not $tv) { $tv = $d }
        foreach ($p in $part) { foreach ($e in @($d.$p.episodes)) { if ($e) { $titles[(Format-Episode $e.season_number $e.episode_number)] = "$($e.name)" } } }
    }
    $orders = @(New-MatchOrder '' "TMDB's own seasons" ([int]$tv.number_of_seasons) ([int]$tv.number_of_episodes) $titles $Files)
    foreach ($g in @((Invoke-Tmdb "/tv/$Tmdb/episode_groups").results | Where-Object { $_ -and "$($_.id)" -match '^[0-9a-f]{24}$' } | Select-Object -First $script:MatchMaxGroups)) {
        $titles = @{}; $seasons = 0; $count = 0
        foreach ($s in @((Invoke-Tmdb "/tv/episode_group/$($g.id)").groups)) {
            if (-not $s) { continue }
            if ([int]$s.order -gt 0) { $seasons++ }
            # Kodi's scraper: the season is the group's place in the list, the episode its place in the group.
            foreach ($e in @($s.episodes)) { if ($e) { $titles[(Format-Episode $s.order ([int]$e.order + 1))] = "$($e.name)"; $count++ } }
        }
        $orders += New-MatchOrder $g.id "$($g.name)" $seasons $count $titles $Files
    }
    $n = 0
    $orders = @($orders | ForEach-Object { [pscustomobject]@{ o = $_; n = $n }; $n++ } | Sort-Object @{ Expression = { $_.o.matched }; Descending = $true }, n | ForEach-Object { $_.o })
    return [ordered]@{ series = (ConvertTo-MatchSeries $tv); orders = @($orders) }
}

function Get-MatchOrders([int]$Id, [string]$Tmdb) { return Get-SeriesOrders $Tmdb (Get-ShowFiles (Get-MatchShow $Id).dir) }

# ---------------------------------------------------------------- apply
function Set-ShowMatch([int]$Id, [string]$Tmdb, [string]$Group) {
    if ($Id -le 0) { throw 'Unknown TV show' }
    if ($Tmdb -notmatch '^\d{1,10}$') { throw 'Unknown series' }
    if ($Group -and $Group -notmatch '^[0-9a-f]{24}$') { throw 'Unknown episode order' }
    $show = Get-MatchShow $Id
    if (Test-MatchTooBig $show.episodes) { throw "This show has $($show.episodes) episodes, more than the safeguard lets Kodi rebuild at once. Use `"Allow a mass removal`" (TVs page) and try again. Nothing was changed." }
    $tv = Invoke-Tmdb "/tv/$Tmdb"
    if (-not $tv.id) { throw 'TMDB did not answer. Nothing was changed.' }
    if ($Group -and @((Invoke-Tmdb "/tv/$Tmdb/episode_groups").results | ForEach-Object { $_.id }) -notcontains $Group) { throw 'That episode order is not of this series. Nothing was changed.' }
    $same = "path = (SELECT v.strPath FROM $($show.db).tvshow_view v WHERE v.idShow = $Id LIMIT 1)"
    $last = Get-LastMatchRequest $same
    if ($last -and $last.status -eq 'running') { throw "$($last.by) is still working on this show. Try again when it finishes." }

    $undo = Write-MatchNfo $show.dir (Get-MatchUrl $Tmdb $Group)
    try {
        # A request still waiting is replaced. The path is copied by the server, so accents and quotes stay exact.
        $r = Q ("UPDATE kodi_shared.match_requests SET status = 'failed', result = 'Replaced by a newer choice.', done_at = NOW() WHERE status = 'pending' AND $same; " +
                "INSERT INTO kodi_shared.match_requests (db_name, show_id, path, title, tmdb_id, group_id, requested_at) " +
                "SELECT '$($show.db)', v.idShow, v.strPath, LEFT(v.c00, 255), '$Tmdb', $(if ($Group) { "'$Group'" } else { 'NULL' }), NOW() FROM $($show.db).tvshow_view v WHERE v.idShow = $Id LIMIT 1; " +
                "SELECT LAST_INSERT_ID();")
        $new = if ($r) { [int]$r[-1][0] } else { 0 }
        if ($new -le 0) { throw 'The request could not be saved.' }
    } catch { & $undo; throw }
    Add-Activity $bin $cnf 'match' "Match changed: $($show.title)" "to $($tv.name) (TMDB $Tmdb)$(if ($Group) { ', another episode order' }), PC dashboard"
    return [ordered]@{ ok = $true; request = $new; message = 'Saved. A TV now has Kodi read the show again.' }
}

# ---------------------------------------------------------------- demo
function Get-DemoMatchFiles {
    return ,@(1..16 | ForEach-Object { $n = 'One Hundred Years of Solitude - S01E{0:00}.mkv' -f $_; [pscustomobject]@{ name = $n; numbers = (Get-EpisodeNumbers $n); nfo = $false } })
}
function Get-DemoMatchInfo([int]$Id) {
    return [ordered]@{ id = $Id; title = 'One Hundred Years of Solitude'; tmdb = '207333'; group = ''; folder = 'One Hundred Years of Solitude (2024)'; files = 16; episodes = 8
                       notes = @(); too_big = $false; has_key = $true; tvs = [ordered]@{ on = @('KODI SALA'); message = '' }; request = $null }
}
function Find-DemoMatchSeries([string]$Text) {
    return ,@([pscustomobject]@{ tmdb = '207333'; title = 'One Hundred Years of Solitude'; original = 'Cien anos de soledad'; year = '2024'; plot = 'The Buendia family in the town of Macondo.'; poster = '/logo.png' },
              [pscustomobject]@{ tmdb = '1'; title = "Another series called $Text"; original = ''; year = '1999'; plot = ''; poster = $null })
}
function Get-DemoMatchOrders([string]$Tmdb) {
    $files = Get-DemoMatchFiles
    $tmdbOrder = @{}; $absolute = @{}
    foreach ($i in 1..16) {
        $tmdbOrder[(Format-Episode ([math]::Ceiling($i / 8)) ((($i - 1) % 8) + 1))] = "Chapter $i"
        $absolute[(Format-Episode 1 $i)] = "Chapter $i"
    }
    $orders = @((New-MatchOrder ('a' * 24) 'Absolute' 1 16 $absolute $files), (New-MatchOrder '' "TMDB's own seasons" 2 16 $tmdbOrder $files))
    return [ordered]@{ series = (Find-DemoMatchSeries '')[0]; orders = $orders }
}
