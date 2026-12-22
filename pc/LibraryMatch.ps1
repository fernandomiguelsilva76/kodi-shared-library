# "Fix match" for TV shows: choose the right series and the episode order that fits the files.
# Dot-sourced by Start-KodiDashboard.ps1 (needs Q, Rows, Get-VideoDb, $bin, $cnf, DashboardFeatures.ps1 and
# LibraryMedia.ps1). The PC only writes the show's tvshow.nfo (a TMDB address) and leaves a request in
# kodi_shared.match_requests: a TV has Kodi read the show again. Nothing is deleted from Kodi by the PC.
# Kodi takes the episode number from the file name only, so a file with the wrong number is renamed, when asked to.

$script:MatchAddon = '1.5.85'      # first TV add-on that carries out the requests
$script:MatchScraper = 'metadata.tvshows.themoviedb.org.python'   # Kodi's "TMDb TV Shows", which reads the address
$script:MatchMaxGroups = 12        # episode orders of one series that are read from TMDB

# ---------------------------------------------------------------- files
# The number in a file name, as Kodi reads it: S01E02, S01E02E03, 1x02. A regex match, or $null.
$script:EpisodeMarks = @('(?i)(?<![a-z0-9])s(\d{1,4})[ ._x-]*e(\d{1,4})((?:[-_ ]*[ex]\d{1,4})*)', '(?i)(?<=^|[ ._\[(-])(\d{1,2})x(\d{1,3})(?!\d)')
function Find-EpisodeMark([string]$Name) {
    foreach ($p in $script:EpisodeMarks) { $m = [regex]::Match($Name, $p); if ($m.Success) { return $m } }
    return $null
}
function Get-EpisodeNumbers([string]$Name) {
    $m = Find-EpisodeMark $Name
    if (-not $m) { return ,@() }
    $eps = @([int]$m.Groups[2].Value)
    foreach ($x in [regex]::Matches($m.Groups[3].Value, '\d+')) { $eps += [int]$x.Value }
    return ,@($eps | ForEach-Object { [pscustomobject]@{ season = [int]$m.Groups[1].Value; episode = $_ } })
}

function Format-Episode([int]$Season, [int]$Episode) { return 'S{0:00}E{1:00}' -f $Season, $Episode }

# A path to compare with another: whole (no short names such as PROGRA~1, which are the same folder) and in lower case.
function Get-PathKey([string]$Path) {
    try { return [IO.Path]::GetFullPath($Path).TrimEnd('\', '/').ToLowerInvariant() } catch { return "$Path".TrimEnd('\', '/').ToLowerInvariant() }
}

function Get-ShowFiles([string]$Dir) {
    $out = @(); $root = $Dir.TrimEnd('\').Length + 1
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { Test-IsVideo $_ } | Sort-Object FullName)) {
        $out += [pscustomobject]@{ name = $f.Name; rel = $f.FullName.Substring($root); full = $f.FullName; created = $f.CreationTime
                                   numbers = (Get-EpisodeNumbers $f.BaseName)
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
    # 'waiting' is a request with renamed files; 'preparing' one that this PC did not finish.
    $r = Rows ("SELECT id, CASE status WHEN 'waiting' THEN 'pending' WHEN 'preparing' THEN 'failed' ELSE status END, IFNULL(result, ''), IFNULL(run_by, ''), IFNULL(new_show_id, ''), TIMESTAMPDIFF(MINUTE, requested_at, NOW()), tmdb_id, IFNULL(group_id, '') " +
               "FROM kodi_shared.match_requests WHERE $Where ORDER BY id DESC LIMIT 1") @('id', 'status', 'result', 'by', 'new_id', 'mins', 'tmdb', 'group')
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
    $request = Get-LastMatchRequest (Get-MatchWhere $show); $renamed = 0
    if ($request) { $d = Get-RequestRenames ([int]$request.id); if ($d -and -not $d.undo) { $renamed = @($d.files | Where-Object { $_.video }).Count } }
    return [ordered]@{
        id = $Id; title = $show.title; tmdb = $(if ($nfo.tmdb) { $nfo.tmdb } else { $show.tmdb }); group = $nfo.group
        folder = (Split-Path $show.dir -Leaf); files = $files.Count; episodes = $show.episodes; notes = @($notes)
        too_big = (Test-MatchTooBig $show.episodes); has_key = [bool](Get-DashConfig).tmdb.key; tvs = (Get-MatchTvs)
        request = $request; renamed = $renamed; sonarr = (Test-SonarrSet)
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
# One episode order against the files. $List: its episodes in order, @{ code; title; id } (id: TMDB's, the same in every order).
function New-MatchOrder([string]$Group, [string]$Name, [int]$Seasons, [int]$Episodes, $List, $Files) {
    $rows = @(); $matched = 0; $titles = @{}
    foreach ($e in $List) { $titles[$e.code] = $e.title }
    foreach ($f in $Files) {
        $codes = @($f.numbers | ForEach-Object { Format-Episode $_.season $_.episode })
        $found = @($codes | Where-Object { $titles.ContainsKey($_) })
        $ok = [bool]($codes.Count -and $found.Count -eq $codes.Count)
        if ($ok) { $matched++ }
        $rows += [pscustomobject]@{ file = $f.name; rel = $f.rel; code = ($codes -join ' + '); ok = $ok; title = (@($found | ForEach-Object { $titles[$_] }) -join ' + ')
                                    fixed = ($codes.Count -gt 1); to = ''; to_title = ''; why = '' }
    }
    return [pscustomobject]@{ group = $Group; name = $Name; seasons = $Seasons; episodes = $Episodes; matched = $matched; total = @($Files).Count; rows = @($rows); list = @($List) }
}
function New-OrderEpisode([int]$Season, [int]$Episode, [string]$Title, [string]$Id) {
    return [pscustomobject]@{ code = (Format-Episode $Season $Episode); title = $Title; id = $Id; plain = (ConvertTo-PlainTitle $Title) }
}

# ---------------------------------------------------------------- the right episode for each file
# Letters and digits only, no accents, so a title in a file name can be compared with TMDB's.
function ConvertTo-PlainTitle([string]$Text) {
    $t = $Text.Normalize([Text.NormalizationForm]::FormD) -replace '\p{M}', '' -replace "['\u2019]", ''
    return ($t.ToLowerInvariant() -replace '[^\p{L}\p{N}]+', ' ').Trim()
}

# The one episode whose title is written in the file name, or $null. Titles that say nothing ("Episode 3") do not count.
function Find-EpisodeByTitle([string]$BaseName, $Episodes) {
    $m = Find-EpisodeMark $BaseName
    $rest = ' ' + (ConvertTo-PlainTitle $(if ($m) { $BaseName.Substring($m.Index + $m.Length) } else { $BaseName })) + ' '
    $best = $null; $length = 0; $twice = $false
    foreach ($e in $Episodes) {
        $t = $e.plain
        if ($t.Length -lt 5 -or $t -match '^(episode|episodio|chapter|capitulo|part|parte)( \w+)?$' -or -not $rest.Contains(" $t ")) { continue }
        if ($t.Length -gt $length) { $best = $e; $length = $t.Length; $twice = $false } elseif ($t.Length -eq $length) { $twice = $true }
    }
    if ($twice) { return $null }
    return $best
}

# Fills in, for every order, the episode suggested for each file that has none (or that carries another one's title).
function Add-MatchSuggestions($Orders, $Files) {
    foreach ($o in $Orders) {
        $byCode = @{}; $byId = @{}; $run = @()
        foreach ($e in $o.list) { $byCode[$e.code] = $e; if ($e.id) { $byId[$e.id] = $e }; if ($e.code -notmatch '^S00E') { $run += $e } }
        for ($i = 0; $i -lt $o.rows.Count; $i++) {
            $row = $o.rows[$i]; $f = $Files[$i]; $n = @($f.numbers)
            if ($n.Count -gt 1) { continue }
            $hit = Find-EpisodeByTitle ([IO.Path]::GetFileNameWithoutExtension($f.name)) $o.list
            if ($hit) { $why = 'the title in the file name' }
            elseif ($row.ok -or -not $n.Count) { continue }
            else {
                foreach ($other in $Orders) {       # the same number means something in another order of this series
                    if ($other.group -eq $o.group) { continue }
                    $same = @($other.list | Where-Object { $_.code -eq $row.code -and $_.id }) | Select-Object -First 1
                    if ($same -and $byId[$same.id]) { $hit = $byId[$same.id]; $why = "its number in `"$($other.name)`""; break }
                }
                if (-not $hit -and $n[0].season -eq 1 -and $n[0].episode -ge 1 -and $n[0].episode -le $run.Count) { $hit = $run[$n[0].episode - 1]; $why = 'counting every episode from the first' }
            }
            if ($hit -and $hit.code -ne $row.code) { $row.to = $hit.code; $row.to_title = $hit.title; $row.why = $why }
        }
        # Never two files for one episode: such a suggestion is dropped, and its file keeps the number it has.
        do {
            $dropped = $false; $count = @{}
            foreach ($r in $o.rows) { foreach ($c in $(if ($r.to) { @($r.to) } else { @("$($r.code)" -split ' \+ ') })) { $count[$c] = 1 + [int]$count[$c] } }
            foreach ($r in $o.rows) { if ($r.to -and $count[$r.to] -gt 1) { $r.to = ''; $r.to_title = ''; $r.why = ''; $dropped = $true } }
        } while ($dropped)
    }
    # not for the page
    foreach ($o in $Orders) { foreach ($e in $o.list) { $e.PSObject.Properties.Remove('plain'); $e.PSObject.Properties.Remove('id') } }
}

# TMDB's own seasons, and the other orders it has for the series (absolute, DVD, production...), best fit first.
function Get-SeriesOrders([string]$Tmdb, $Files) {
    if ($Tmdb -notmatch '^\d{1,10}$') { throw 'Unknown series' }
    if (-not (Get-DashConfig).tmdb.key) { throw 'Add your TMDB key in Settings (TMDB and ratings) first.' }
    $tv = Invoke-Tmdb "/tv/$Tmdb"
    $wanted = @(@($tv.seasons) | Where-Object { $_ } | ForEach-Object { [int]$_.season_number } | Sort-Object -Unique)
    $list = @()
    for ($i = 0; $i -lt $wanted.Count; $i += 19) {       # TMDB takes at most 20 parts in one request
        $part = @($wanted | Select-Object -Skip $i -First 19 | ForEach-Object { "season/$_" })
        $d = Invoke-Tmdb ("/tv/$Tmdb" + '?append_to_response=' + ($part -join ','))
        foreach ($p in $part) { foreach ($e in @($d.$p.episodes)) { if ($e) { $list += New-OrderEpisode $e.season_number $e.episode_number "$($e.name)" "$($e.id)" } } }
    }
    $orders = @(New-MatchOrder '' "TMDB's own seasons" ([int]$tv.number_of_seasons) ([int]$tv.number_of_episodes) $list $Files)
    foreach ($g in @((Invoke-Tmdb "/tv/$Tmdb/episode_groups").results | Where-Object { $_ -and "$($_.id)" -match '^[0-9a-f]{24}$' } | Select-Object -First $script:MatchMaxGroups)) {
        $list = @(); $seasons = 0
        foreach ($s in @((Invoke-Tmdb "/tv/episode_group/$($g.id)").groups | Where-Object { $_ } | Sort-Object { [int]$_.order })) {
            if ([int]$s.order -gt 0) { $seasons++ }
            # Kodi's scraper: the season is the group's place in the list, the episode its place in the group.
            foreach ($e in @(@($s.episodes) | Where-Object { $_ } | Sort-Object { [int]$_.order })) { $list += New-OrderEpisode $s.order ([int]$e.order + 1) "$($e.name)" "$($e.id)" }
        }
        $orders += New-MatchOrder $g.id "$($g.name)" $seasons $list.Count $list $Files
    }
    Add-MatchSuggestions $orders $Files
    $n = 0
    $orders = @($orders | ForEach-Object { [pscustomobject]@{ o = $_; n = $n }; $n++ } | Sort-Object @{ Expression = { $_.o.matched }; Descending = $true }, n | ForEach-Object { $_.o })
    return [ordered]@{ series = (ConvertTo-MatchSeries $tv); orders = @($orders) }
}

function Get-MatchOrders([int]$Id, [string]$Tmdb) { return Get-SeriesOrders $Tmdb (Get-ShowFiles (Get-MatchShow $Id).dir) }

# ---------------------------------------------------------------- file names
# The same name with another number: only the number changes (added at the end when there was none).
function Get-EpisodeFileName([string]$Name, [int]$Season, [int]$Episode) {
    $ext = [IO.Path]::GetExtension($Name); $base = [IO.Path]::GetFileNameWithoutExtension($Name)
    $code = Format-Episode $Season $Episode
    $m = Find-EpisodeMark $base
    $new = if ($m) { $base.Substring(0, $m.Index) + $code + $base.Substring($m.Index + $m.Length) } else { "$base $code" }
    $check = Get-EpisodeNumbers $new
    if ($check.Count -ne 1 -or $check[0].season -ne $Season -or $check[0].episode -ne $Episode) { throw "Could not work out the new name of '$Name'." }
    return $new + $ext
}

# What has to be renamed for the chosen episodes: each video with its subtitles, .nfo and pictures (same name, other
# ending). $Changes: @{ rel; code }. Throws before anything is touched when a name is taken.
function Get-RenamePlan($Files, $Changes) {
    $plan = @(); $picked = @{}
    foreach ($c in $Changes) {
        $f = @($Files | Where-Object { $_.rel -ceq "$($c.rel)" }) | Select-Object -First 1
        if (-not $f) { throw 'The files in this folder changed. Open the show again and retry. Nothing was changed.' }
        if ("$($c.code)" -notmatch '^S(\d{2,4})E(\d{2,4})$') { throw 'Unknown episode number' }
        $s = [int]$Matches[1]; $e = [int]$Matches[2]
        if (@($f.numbers).Count -gt 1) { throw "'$($f.name)' has more than one episode: its number cannot be changed here." }
        if ($picked[$f.rel]) { throw 'The same file was sent twice' }
        $picked[$f.rel] = Format-Episode $s $e
        if (@($f.numbers).Count -and (Format-Episode $f.numbers[0].season $f.numbers[0].episode) -eq $picked[$f.rel]) { continue }
        $dir = Split-Path $f.full -Parent; $base = [IO.Path]::GetFileNameWithoutExtension($f.name)
        $newName = Get-EpisodeFileName $f.name $s $e; $newBase = [IO.Path]::GetFileNameWithoutExtension($newName)
        $plan += [pscustomobject]@{ dir = $dir; old = $f.name; new = $newName; video = $true }
        $longer = @($Files | Where-Object { $_.full -ne $f.full -and (Split-Path $_.full -Parent) -eq $dir } | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.name) } |
                    Where-Object { $_.Length -gt $base.Length -and $_.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) })
        foreach ($x in @(Get-ChildItem -LiteralPath $dir -File)) {
            if ($x.Name -eq $f.name -or (Test-IsVideo $x) -or -not $x.Name.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) -or $x.Name.Substring($base.Length) -notmatch '^[.-]') { continue }
            if (@($longer | Where-Object { $x.Name.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count) { continue }     # of another video
            $plan += [pscustomobject]@{ dir = $dir; old = $x.Name; new = $newBase + $x.Name.Substring($base.Length); video = $false }
        }
    }
    $taken = @{}
    foreach ($f in $Files) { foreach ($c in $(if ($picked[$f.rel]) { @($picked[$f.rel]) } else { @($f.numbers | ForEach-Object { Format-Episode $_.season $_.episode }) })) {
        if ($taken[$c] -and ($picked[$f.rel] -or $taken[$c] -eq 'picked')) { throw "Two files would be $c. Choose another episode for one of them. Nothing was changed." }
        $taken[$c] = $(if ($picked[$f.rel]) { 'picked' } else { 'kept' }) } }
    Test-RenamePlan $plan
    return ,$plan
}

function Test-RenamePlan($Plan) {
    $olds = @{}; $news = @{}
    foreach ($p in $Plan) { $olds[(Join-Path $p.dir $p.old).ToLower()] = $true }
    foreach ($p in $Plan) {
        $to = (Join-Path $p.dir $p.new).ToLower()
        if ($news[$to] -or ((Test-Path -LiteralPath $to) -and -not $olds[$to])) { throw "There is already a file called '$($p.new)'. Nothing was changed." }
        $news[$to] = $true
    }
}

# Renames everything or nothing: after a failure (a file in use) the ones already done get their names back.
function Invoke-RenamePlan($Plan) {
    $done = New-Object Collections.ArrayList
    $left = @($Plan | ForEach-Object { [pscustomobject]@{ from = (Join-Path $_.dir $_.old); to = (Join-Path $_.dir $_.new) } })
    try {
        while ($left.Count) {
            $free = @($left | Where-Object { -not (Test-Path -LiteralPath $_.to) }) | Select-Object -First 1
            if ($free) { [IO.File]::Move($free.from, $free.to); [void]$done.Add(@($free.from, $free.to)); $left = @($left | Where-Object { $_ -ne $free }) }
            else {      # two files swap numbers: one steps aside
                $aside = $left[0].from + '.fix-match-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
                [IO.File]::Move($left[0].from, $aside); [void]$done.Add(@($left[0].from, $aside)); $left[0].from = $aside
            }
        }
    } catch {
        $why = $_.Exception.GetBaseException().Message; $stuck = @()
        for ($i = $done.Count - 1; $i -ge 0; $i--) { try { [IO.File]::Move($done[$i][1], $done[$i][0]) } catch { $stuck += $done[$i][1] } }
        if ($stuck) { throw "A file could not be renamed ($why), and these could not get their old name back: $($stuck -join ', ')" }
        throw "A file could not be renamed, maybe because it is being played: $why Nothing was changed."
    }
}

# ---------------------------------------------------------------- Sonarr
# Sonarr looks for its files by name: without this it would take a renamed one as missing and download it again.
# Returns the ids of the episodes it stopped monitoring.
function Stop-SonarrEpisodes([string]$Dir, [string[]]$Paths) {
    if (-not (Test-SonarrSet)) { return ,@() }
    $series = @(Invoke-Arr 'sonarr' '/api/v3/series' -TimeoutSec 20) | Where-Object { $_ -and (Get-PathKey $_.path) -eq (Get-PathKey $Dir) } | Select-Object -First 1
    if (-not $series) { return ,@() }
    $keys = @($Paths | ForEach-Object { Get-PathKey $_ })
    $files = @(Invoke-Arr 'sonarr' "/api/v3/episodefile?seriesId=$($series.id)" -TimeoutSec 20 | Where-Object { $_ -and $keys -contains (Get-PathKey $_.path) } | ForEach-Object { [int]$_.id })
    if (-not $files.Count) { return ,@() }
    $ids = @(Invoke-Arr 'sonarr' "/api/v3/episode?seriesId=$($series.id)" -TimeoutSec 20 | Where-Object { $_ -and $_.monitored -and $files -contains [int]$_.episodeFileId } | ForEach-Object { [int]$_.id })
    if ($ids.Count) { Set-SonarrMonitored $ids $false }
    return ,$ids
}
function Set-SonarrMonitored([int[]]$Ids, [bool]$On) { Invoke-Arr 'sonarr' '/api/v3/episode/monitor' 'PUT' @{ episodeIds = @($Ids); monitored = $On } -TimeoutSec 20 | Out-Null }
function Test-SonarrSet { $c = (Get-DashConfig).sonarr; return [bool]($c -and $c.url -and $c.key) }

# ---------------------------------------------------------------- apply
# What a request says about renamed files: { undo, sonarr: [ids], files: [{ dir, old, new, video, plays, last }] }.
# dir is the folder inside the show's ('' or 'Season 01/'). Travels in base64: names can have any character.
function ConvertTo-RenameSql($Data) {
    $b = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Data -Depth 5 -Compress)))
    if ($b.Length -gt 24000) { throw 'Too many files at once. Fix one season at a time. Nothing was changed.' }
    return "FROM_BASE64('$b')"
}
function Get-RequestRenames([int]$RequestId) {
    $r = Q "SELECT HEX(IFNULL(renames, '')) FROM kodi_shared.match_requests WHERE id = $RequestId"
    if (-not $r -or "$($r[0][0])" -notmatch '^([0-9A-Fa-f]{2})+$') { return $null }
    $hex = $r[0][0]; $bytes = New-Object byte[] ($hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16) }
    return ([Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json)
}

function Get-MatchWhere($Show) { return "path = (SELECT v.strPath FROM $($Show.db).tvshow_view v WHERE v.idShow = $($Show.id) LIMIT 1)" }

function Assert-ShowFree($Show, $Last) {
    if ($Last -and $Last.status -eq 'running') { throw "$($Last.by) is still working on this show. Try again when it finishes." }
}

function Assert-NotPlaying($Show) {
    foreach ($c in (Q "SELECT IFNULL(name, ''), IFNULL(now_playing, '') FROM kodi_shared.clients WHERE np_updated > NOW() - INTERVAL 180 SECOND")) {
        if ("$($c[1])".StartsWith("$($Show.title) S", [StringComparison]::OrdinalIgnoreCase)) { throw "$($c[0]) is playing this show. Try again when it stops. Nothing was changed." }
    }
}

function Add-MatchRequest($Show, [string]$Tmdb, [string]$Group, [string]$Status, [string]$Renames) {
    # The path is copied by the server, so accents and quotes stay exact.
    $r = Q ("INSERT INTO kodi_shared.match_requests (db_name, show_id, path, title, tmdb_id, group_id, requested_at, status, renames) " +
            "SELECT '$($Show.db)', v.idShow, v.strPath, LEFT(v.c00, 255), '$Tmdb', $(if ($Group) { "'$Group'" } else { 'NULL' }), NOW(), '$Status', $(if ($Renames) { $Renames } else { 'NULL' }) " +
            "FROM $($Show.db).tvshow_view v WHERE v.idShow = $($Show.id) LIMIT 1; SELECT LAST_INSERT_ID();")
    $new = if ($r) { [int]$r[-1][0] } else { 0 }
    if ($new -le 0) { throw 'The request could not be saved. Nothing was changed.' }
    return $new
}

# Saves the choice: tvshow.nfo, the new file names and the request for a TV. Any failure puts everything back.
# $Plan: what to rename; $Monitor: Sonarr episodes to monitor again (undo).
function Save-ShowMatch($Show, [string]$Tmdb, [string]$Group, $Plan, [bool]$Sonarr, $Last, [bool]$Undo, [int[]]$Monitor) {
    $where = Get-MatchWhere $Show
    $id = 0; $stopped = @(); $nfoBack = $null; $reverse = $null     # what to put back after a failure
    try {
        $data = $null; $renames = ''
        $waiting = if ($Last -and $Last.status -eq 'pending') { Get-RequestRenames ([int]$Last.id) } else { $null }
        if (@($Plan).Count -or $waiting) {
            $data = [ordered]@{ undo = $Undo; sonarr = @(); files = (Join-Renames $Show $Plan $waiting) }
            if ($waiting -and -not $Undo) { $data.sonarr = @($waiting.sonarr | Where-Object { $_ }) }
            if (@($Plan).Count) {
                Assert-NotPlaying $Show
                if ($Sonarr) {
                    $paths = @($Plan | Where-Object { $_.video } | ForEach-Object { Join-Path $_.dir $_.old })
                    try { $stopped = Stop-SonarrEpisodes $Show.dir $paths } catch { throw "Sonarr did not answer ($($_.Exception.Message)). Start it, or turn off the Sonarr option, and try again. Nothing was changed." }
                    if ($stopped.Count) { $data.sonarr = @(@($data.sonarr) + $stopped | Select-Object -Unique) }
                }
            }
            $renames = ConvertTo-RenameSql $data
            # Kept before the first file changes its name, so it can be undone even if this PC stops half way.
            $id = Add-MatchRequest $Show $Tmdb $Group 'preparing' $renames
        }
        $nfoBack = Write-MatchNfo $Show.dir (Get-MatchUrl $Tmdb $Group)
        if (@($Plan).Count) {
            Invoke-RenamePlan $Plan
            $reverse = @($Plan | ForEach-Object { [pscustomobject]@{ dir = $_.dir; old = $_.new; new = $_.old } })
        }
        # A request still waiting is replaced. Requests with renamed files wait as 'waiting': an add-on before
        # 1.5.85 only looks for 'pending' and would lose what was watched.
        if (-not $id) { $id = Add-MatchRequest $Show $Tmdb $Group 'pending' '' }
        else { Q "UPDATE kodi_shared.match_requests SET status = 'waiting' WHERE id = $id" | Out-Null }
    } catch {
        $err = $_.Exception.Message
        if ($reverse) { try { Invoke-RenamePlan $reverse } catch { $err += ' ' + $_.Exception.Message } }
        if ($nfoBack) { try { & $nfoBack } catch { $err += ' tvshow.nfo: ' + $_.Exception.Message } }
        if ($stopped.Count) { try { Set-SonarrMonitored $stopped $true } catch { $err += ' Sonarr no longer monitors these episodes: turn it on again there.' } }
        if ($id) { try { Q "UPDATE kodi_shared.match_requests SET status = 'failed', renames = NULL, result = 'Not saved.', done_at = NOW() WHERE id = $id" | Out-Null } catch { } }
        throw $err
    }
    try { Q "UPDATE kodi_shared.match_requests SET status = 'failed', result = 'Replaced by a newer choice.', done_at = NOW() WHERE status IN ('pending', 'waiting') AND id < $id AND $where" | Out-Null } catch { }
    if ($Monitor) { try { Set-SonarrMonitored $Monitor $true } catch { } }
    $script:unmatched = $null
    return $id
}

# The renamed files for the TV, with what was watched. A request that no TV has carried out yet is joined with the new
# one, because Kodi still knows those files by their first name.
function Join-Renames($Show, $Plan, $Waiting) {
    $watched = @{}
    if (@($Plan).Count) {
        $shares = @(Get-Shares)
        foreach ($w in (Q ("SELECT p.strPath, f.strFilename, f.playCount, IFNULL(f.lastPlayed, '') FROM $($Show.db).episode e JOIN $($Show.db).files f ON f.idFile = e.idFile " +
                           "JOIN $($Show.db).path p ON p.idPath = f.idPath WHERE e.idShow = $($Show.id) AND f.playCount > 0"))) {
            $local = ConvertTo-LocalPath ($w[0] + $w[1]) $shares
            if ($local) { $watched[(Get-PathKey $local)] = @((Int $w[2]), "$($w[3])") }
        }
    }
    $out = @(); $used = @{}
    $now = @{}; foreach ($p in $Plan) { $now[(Get-PathKey (Join-Path $p.dir $p.old))] = $p }
    foreach ($o in @($(if ($Waiting) { $Waiting.files }))) {
        if (-not $o) { continue }
        $key = Get-PathKey (Join-Path (Join-Path $Show.dir ("$($o.dir)" -replace '/', '\')) $o.new)
        $n = $now[$key]
        if ($n) { $used[$key] = $true; $o.new = $n.new }
        if ($o.new -cne $o.old) { $out += $o }
    }
    foreach ($p in $Plan) {
        $key = Get-PathKey (Join-Path $p.dir $p.old)
        if ($used[$key]) { continue }
        $rel = $p.dir.Substring($Show.dir.Length).Trim('\') -replace '\\', '/'
        $w = $watched[$key]
        $out += [pscustomobject]@{ dir = $(if ($rel) { "$rel/" } else { '' }); old = $p.old; new = $p.new; video = [bool]$p.video
                                   plays = $(if ($w) { $w[0] } else { 0 }); last = $(if ($w) { $w[1] } else { '' }) }
    }
    return ,$out
}

function Set-ShowMatch([int]$Id, [string]$Tmdb, [string]$Group, $Changes = @(), [bool]$Sonarr = $true) {
    if ($Id -le 0) { throw 'Unknown TV show' }
    if ($Tmdb -notmatch '^\d{1,10}$') { throw 'Unknown series' }
    if ($Group -and $Group -notmatch '^[0-9a-f]{24}$') { throw 'Unknown episode order' }
    $show = Get-MatchShow $Id
    if (Test-MatchTooBig $show.episodes) { throw "This show has $($show.episodes) episodes, more than the safeguard lets Kodi rebuild at once. Use `"Allow a mass removal`" (TVs page) and try again. Nothing was changed." }
    $tv = Invoke-Tmdb "/tv/$Tmdb"
    if (-not $tv.id) { throw 'TMDB did not answer. Nothing was changed.' }
    if ($Group -and @((Invoke-Tmdb "/tv/$Tmdb/episode_groups").results | ForEach-Object { $_.id }) -notcontains $Group) { throw 'That episode order is not of this series. Nothing was changed.' }
    $last = Get-LastMatchRequest (Get-MatchWhere $show)
    Assert-ShowFree $show $last
    $changes = @($Changes | Where-Object { $_ })
    $plan = @(); if ($changes.Count) { $plan = Get-RenamePlan (Get-ShowFiles $show.dir) $changes }
    $new = Save-ShowMatch $show $Tmdb $Group $plan $Sonarr $last $false @()
    $videos = @($plan | Where-Object { $_.video }).Count
    Add-Activity $bin $cnf 'match' "Match changed: $($show.title)" "to $($tv.name) (TMDB $Tmdb)$(if ($Group) { ', another episode order' })$(if ($videos) { ", $videos file(s) renamed" }), PC dashboard"
    return [ordered]@{ ok = $true; request = $new; message = 'Saved. A TV now has Kodi read the show again.' }
}

# The names the files had before the last fix of this show.
function Undo-ShowMatch([int]$Id) {
    if ($Id -le 0) { throw 'Unknown TV show' }
    $show = Get-MatchShow $Id
    if (Test-MatchTooBig $show.episodes) { throw 'This show has more episodes than the safeguard lets Kodi rebuild at once. Nothing was changed.' }
    $last = Get-LastMatchRequest (Get-MatchWhere $show)
    Assert-ShowFree $show $last
    $data = if ($last) { Get-RequestRenames ([int]$last.id) } else { $null }
    if (-not $data -or $data.undo) { throw 'There are no names to put back.' }
    $plan = @()
    foreach ($f in @($data.files)) {
        if (-not $f -or "$($f.old)$($f.new)" -match '[\\/:]' -or "$($f.dir)" -match '(^|/)\.\.(/|$)|[\\:]') { continue }
        $dir = Join-Path $show.dir ("$($f.dir)" -replace '/', '\').TrimEnd('\')
        if (Test-Path -LiteralPath (Join-Path $dir $f.new) -PathType Leaf) { $plan += [pscustomobject]@{ dir = $dir.TrimEnd('\'); old = $f.new; new = $f.old; video = [bool]$f.video } }
    }
    if (-not $plan.Count) { throw 'The renamed files are no longer in the folder.' }
    Test-RenamePlan $plan
    $new = Save-ShowMatch $show $last.tmdb $last.group $plan $false $last $true @($data.sonarr | Where-Object { $_ })
    Add-Activity $bin $cnf 'match' "File names put back: $($show.title)" 'PC dashboard'
    return [ordered]@{ ok = $true; request = $new; message = 'The old names are back. A TV now has Kodi read the show again.' }
}

# ---------------------------------------------------------------- episodes Kodi did not recognize
# Video files with an episode number that were already in a show's folder at the last library update, and still are
# not in the library. Kept for 10 minutes, because it reads the folders.
$script:unmatched = $null
function Get-UnmatchedEpisodes {
    if ($script:unmatched -and $script:unmatched.at -gt (Get-Date).AddMinutes(-10)) { return ,$script:unmatched.list }
    $out = @(); $db = Get-VideoDb
    $scan = if ($db) { Q "SELECT DATE_FORMAT(last_finished, '%Y-%m-%d %H:%i:%s') FROM kodi_shared.tasks WHERE task = 'scan' AND last_finished IS NOT NULL" } else { $null }
    if ($scan -and (Q "SHOW TABLES FROM kodi_shared LIKE 'match_requests'")) {
        $before = [datetime]::ParseExact($scan[0][0], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture).AddMinutes(-15)
        $shares = @(Get-Shares); $known = @{}
        foreach ($r in (Q "SELECT strPath, strFileName FROM $db.episode_view")) { $l = ConvertTo-LocalPath ($r[0] + $r[1]) $shares; if ($l) { $known[(Get-PathKey $l)] = $true } }
        $shows = Rows ("SELECT v.idShow, v.c00, v.strPath FROM $db.tvshow_view v WHERE IFNULL(v.strPath, '') <> '' AND NOT EXISTS (SELECT 1 FROM kodi_shared.match_requests m " +
                       "WHERE m.path = v.strPath AND m.status IN ('pending', 'waiting', 'running'))") @('id', 'title', 'path')
        foreach ($s in $shows) {
            $dir = ConvertTo-LocalPath $s.path $shares
            if (-not $dir -or @($shares | Where-Object { $_.TrimEnd('\') -ieq $dir.TrimEnd('\') }).Count -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
            $names = @(Get-ShowFiles ([IO.Path]::GetFullPath($dir)) | ForEach-Object { $_ } | Where-Object { $_.numbers.Count -and $_.created -lt $before -and -not $known[(Get-PathKey $_.full)] -and
                       "\$($_.rel)" -notmatch '(?i)\\(extras|featurettes|behind the scenes|deleted scenes|trailers|samples?)\\' } | ForEach-Object { $_.name })
            if ($names.Count) { $out += [pscustomobject]@{ id = $s.id; title = $s.title; files = $names } }
        }
    }
    $script:unmatched = @{ at = (Get-Date); list = $out }
    return ,$out
}

# ---------------------------------------------------------------- demo
function Get-DemoMatchFiles {
    return ,@(@(2..7 | ForEach-Object { 'S02E{0:00}' -f $_ }) + 'S01E16' | ForEach-Object { $n = "One Hundred Years of Solitude - $_ - WEBDL-1080p.mkv"
        [pscustomobject]@{ name = $n; rel = $n; full = $n; numbers = (Get-EpisodeNumbers $n); nfo = $false } })
}
function Get-DemoMatchInfo([int]$Id) {
    return [ordered]@{ id = $Id; title = 'One Hundred Years of Solitude'; tmdb = '207333'; group = ''; folder = 'One Hundred Years of Solitude (2024)'; files = 7; episodes = 6
                       notes = @(); too_big = $false; has_key = $true; tvs = [ordered]@{ on = @('KODI SALA'); message = '' }; request = $null; renamed = 0; sonarr = $true }
}
function Find-DemoMatchSeries([string]$Text) {
    return ,@([pscustomobject]@{ tmdb = '207333'; title = 'One Hundred Years of Solitude'; original = 'Cien anos de soledad'; year = '2024'; plot = 'The Buendia family in the town of Macondo.'; poster = '/logo.png' },
              [pscustomobject]@{ tmdb = '1'; title = "Another series called $Text"; original = ''; year = '1999'; plot = ''; poster = $null })
}
function Get-DemoMatchOrders([string]$Tmdb) {
    $files = Get-DemoMatchFiles
    $tmdbOrder = @(); $absolute = @()
    foreach ($i in 1..16) {
        $tmdbOrder += New-OrderEpisode ([math]::Ceiling($i / 8)) ((($i - 1) % 8) + 1) "Chapter $i" "$i"
        $absolute += New-OrderEpisode 1 $i "Chapter $i" "$i"
    }
    $orders = @((New-MatchOrder '' "TMDB's own seasons" 2 16 $tmdbOrder $files), (New-MatchOrder ('a' * 24) 'Absolute' 1 16 $absolute $files))
    Add-MatchSuggestions $orders $files
    return [ordered]@{ series = (Find-DemoMatchSeries '')[0]; orders = $orders }
}
