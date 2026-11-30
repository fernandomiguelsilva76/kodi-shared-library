# Library media for the dashboard: artwork, title details, and the ratings refresh (Radarr / TMDB).
# Dot-sourced by Start-KodiDashboard.ps1 and Sync-KodiBackups.ps1 (needs Q, Rows, Get-VideoDb, $bin, $cnf
# and DashboardFeatures.ps1). Kodi already scraped everything: this only reads its tables, and the ratings
# refresh only updates or adds rows in its `rating` table. It never deletes anything.

$script:Inv = [Globalization.CultureInfo]::InvariantCulture
$script:ArtExt = @('.jpg', '.jpeg', '.png', '.webp', '.gif', '.tbn')
# Kodi library database versions whose `rating` table this was written for (Kodi 19, 20, 21).
$script:RatingSchemas = @('myvideos119', 'myvideos121', 'myvideos131')

# ---------------------------------------------------------------- artwork
# Kodi keeps the address it scraped: TMDB images are asked in a smaller size (fast on phones),
# local files (poster.jpg next to the movie) are served from the share by /api/art.
function Convert-ArtUrl([string]$Url, [string]$Size = 'w342') {
    if (-not $Url) { return $null }
    if ($Url -like 'image://*') { $Url = [uri]::UnescapeDataString($Url.Substring(8)).TrimEnd('/') }
    if ($Url -match '^https?://image\.tmdb\.org/t/p/[^/]+/(.+)$') { return "https://image.tmdb.org/t/p/$Size/$($Matches[1])" }
    if ($Url -match '^https?://') { return $Url }
    return '/api/art?p=' + [uri]::EscapeDataString($Url)
}

# The file on this PC for a local artwork address, only inside the shared folders and only images.
function Resolve-ArtFile([string]$KodiPath) {
    $shares = @(Get-Shares)
    $local = ConvertTo-LocalPath $KodiPath $shares
    if (-not $local) { return $null }
    try { $full = [IO.Path]::GetFullPath($local) } catch { return $null }
    if ($script:ArtExt -notcontains [IO.Path]::GetExtension($full).ToLower()) { return $null }
    # Both sides through GetFullPath: it also expands short 8.3 names (C:\Users\RUNNER~1), so they compare alike.
    $inside = $shares | Where-Object { try { $full.StartsWith([IO.Path]::GetFullPath($_).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) } catch { $false } }
    if (-not $inside -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
    return $full
}

function Get-ArtContentType([string]$File) {
    switch ([IO.Path]::GetExtension($File).ToLower()) { '.png' { 'image/png' } '.webp' { 'image/webp' } '.gif' { 'image/gif' } default { 'image/jpeg' } }
}

# ---------------------------------------------------------------- numbers (always with a dot)
function ConvertTo-Num([string]$Text) {
    $v = 0.0
    if ([double]::TryParse("$Text", [Globalization.NumberStyles]::Float, $script:Inv, [ref]$v)) { return $v }
    return $null
}
function Format-Num([double]$Value) { return $Value.ToString('0.0##', $script:Inv) }
function Int([string]$Text) { $v = ConvertTo-Num $Text; if ($null -eq $v) { return 0 }; return [int]$v }

# YouTube trailer as Kodi stores it (plugin://plugin.video.youtube/play/?video_id=ID, or the older
# ?action=play_video&videoid=ID) -> the video id, and a link the browser can open.
$script:YtKey = '^[A-Za-z0-9_-]{11}$'
function Get-YouTubeKey([string]$Trailer) {
    if ($Trailer -match '(?:video_?id=|youtube\.com/watch\?v=|youtu\.be/|youtube(?:-nocookie)?\.com/embed/)([A-Za-z0-9_-]{11})') { return $Matches[1] }
    return $null
}
function Convert-TrailerUrl([string]$Trailer) {
    if (-not $Trailer) { return $null }
    $k = Get-YouTubeKey $Trailer
    if ($k) { return "https://www.youtube.com/watch?v=$k" }
    if ($Trailer -match '^https?://') { return $Trailer }
    return $null
}
# The address Kodi plays, in the same style the library already uses (the YouTube add-on understands both).
function Format-TrailerPath([string]$Key, [string]$Current) {
    if ($Current -like '*action=play_video*') { return "plugin://plugin.video.youtube/?action=play_video&videoid=$Key" }
    return "plugin://plugin.video.youtube/play/?video_id=$Key"
}

# ---------------------------------------------------------------- details of one title
$script:RatingNames = @{ imdb = 'IMDb'; themoviedb = 'TMDB'; tmdb = 'TMDB'; trakt = 'Trakt'; tvdb = 'TheTVDB'; metacritic = 'Metacritic'
                         tomatometerallcritics = 'Rotten Tomatoes'; tomatometerallaudience = 'RT Audience'; anidb = 'AniDB'; default = 'Rating' }

function Get-TitleRatings([string]$Db, [string]$MediaType, [int]$Id, [string]$DefaultId) {
    return @(Rows "SELECT rating_id, rating_type, rating, votes FROM $Db.rating WHERE media_type = '$MediaType' AND media_id = $Id ORDER BY rating_type" @('id', 'type', 'rating', 'votes') |
        ForEach-Object {
            $v = ConvertTo-Num $_.rating
            [pscustomobject]@{ source = $(if ($script:RatingNames[$_.type]) { $script:RatingNames[$_.type] } else { $_.type }); type = $_.type
                               rating = $(if ($null -ne $v) { [math]::Round($v, 1) } else { $null }); votes = [long](ConvertTo-Num $_.votes); default = ($_.id -eq $DefaultId) } })
}

function Get-TitleArt([string]$Db, [string]$MediaType, [int]$Id) {
    $art = [ordered]@{}
    foreach ($r in (Rows "SELECT type, url FROM $Db.art WHERE media_type = '$MediaType' AND media_id = $Id" @('type', 'url'))) { $art[$r.type] = $r.url }
    return $art
}

function Get-TitleCast([string]$Db, [string]$MediaType, [int]$Id) {
    return @(Rows ("SELECT a.name, IFNULL(l.role, ''), IFNULL(t.url, '') FROM $Db.actor_link l JOIN $Db.actor a ON a.actor_id = l.actor_id " +
                   "LEFT JOIN $Db.art t ON t.media_id = a.actor_id AND t.media_type = 'actor' AND t.type = 'thumb' " +
                   "WHERE l.media_type = '$MediaType' AND l.media_id = $Id ORDER BY l.cast_order LIMIT 12") @('name', 'role', 'thumb') |
        ForEach-Object { [pscustomobject]@{ name = $_.name; role = $_.role; thumb = (Convert-ArtUrl $_.thumb 'w185') } })
}

# Plot and tagline can hold line breaks and tabs, which would split the CLI output into wrong rows.
function SqlFlat([string]$Col) { return "REPLACE(REPLACE(REPLACE(IFNULL($Col, ''), CHAR(13), ''), CHAR(10), ' '), CHAR(9), ' ')" }

function Get-TitleDetail([string]$Kind, [int]$Id) {
    $db = Get-VideoDb
    if (-not $db) { throw 'No library database yet' }
    if ($Kind -eq 'movie') {
        $m = Rows ("SELECT c00, $(SqlFlat 'c01'), $(SqlFlat 'c03'), IFNULL(LEFT(premiered, 4), ''), IFNULL(c11, ''), IFNULL(c14, ''), IFNULL(c15, ''), " +
                   "IFNULL(c19, ''), IFNULL(playCount, 0), IFNULL(LEFT(lastPlayed, 10), ''), LEFT(IFNULL(dateAdded, ''), 10), " +
                   "IFNULL(ROUND(resumeTimeInSeconds), 0), IFNULL(ROUND(totalTimeInSeconds), 0), IFNULL(strPath, ''), IFNULL(strFileName, ''), IFNULL(c05, ''), IFNULL(c16, '') " +
                   "FROM $db.movie_view WHERE idMovie = $Id") @('title', 'plot', 'tagline', 'year', 'runtime', 'genre', 'director', 'trailer', 'playcount', 'last', 'added',
                                                              'resume', 'total', 'path', 'file', 'rating_id', 'original')
        if (-not $m) { throw 'This movie is no longer in the library' }
        $m = $m[0]
        $art = Get-TitleArt $db 'movie' $Id
        return [ordered]@{
            kind = 'movie'; id = $Id; title = $m.title; original = $(if ($m.original -and $m.original -ne $m.title) { $m.original } else { '' })
            year = $m.year; tagline = $m.tagline; plot = $m.plot; genre = $m.genre; director = $m.director
            runtime = (Int $m.runtime); playcount = (Int $m.playcount); last = $m.last; added = $m.added
            resume = (Int $m.resume); total = (Int $m.total); file = ($m.path + $m.file)
            trailer = (Convert-TrailerUrl $m.trailer)
            poster = (Convert-ArtUrl $art['poster'] 'w342'); fanart = (Convert-ArtUrl $art['fanart'] 'w1280'); logo = (Convert-ArtUrl $art['clearlogo'] 'w300')
            ratings = @(Get-TitleRatings $db 'movie' $Id $m.rating_id)
            ids = @(Rows "SELECT type, value FROM $db.uniqueid WHERE media_type = 'movie' AND media_id = $Id" @('type', 'value'))
            cast = @(Get-TitleCast $db 'movie' $Id)
        }
    }
    if ($Kind -eq 'tvshow') {
        $s = Rows ("SELECT c00, $(SqlFlat 'c01'), IFNULL(LEFT(c05, 4), ''), IFNULL(c08, ''), IFNULL(c14, ''), IFNULL(totalCount, 0), IFNULL(watchedcount, 0), " +
                   "IFNULL(totalSeasons, 0), LEFT(IFNULL(dateAdded, ''), 10), IFNULL(LEFT(lastPlayed, 10), ''), IFNULL(strPath, ''), IFNULL(c04, '') " +
                   "FROM $db.tvshow_view WHERE idShow = $Id") @('title', 'plot', 'year', 'genre', 'studio', 'episodes', 'watched', 'seasons', 'added', 'last', 'path', 'rating_id')
        if (-not $s) { throw 'This TV show is no longer in the library' }
        $s = $s[0]
        $art = Get-TitleArt $db 'tvshow' $Id
        return [ordered]@{
            kind = 'tvshow'; id = $Id; title = $s.title; year = $s.year; plot = $s.plot; genre = $s.genre; studio = $s.studio
            episodes = (Int $s.episodes); watched = (Int $s.watched); added = $s.added; last = $s.last; file = $s.path
            poster = (Convert-ArtUrl $art['poster'] 'w342'); fanart = (Convert-ArtUrl $art['fanart'] 'w1280'); logo = (Convert-ArtUrl $art['clearlogo'] 'w300')
            ratings = @(Get-TitleRatings $db 'tvshow' $Id $s.rating_id)
            ids = @(Rows "SELECT type, value FROM $db.uniqueid WHERE media_type = 'tvshow' AND media_id = $Id" @('type', 'value'))
            cast = @(Get-TitleCast $db 'tvshow' $Id)
            seasons = @(Rows ("SELECT c12, COUNT(*), SUM(IFNULL(playCount, 0) > 0) FROM $db.episode_view WHERE idShow = $Id " +
                              "GROUP BY c12 ORDER BY CAST(c12 AS UNSIGNED)") @('season', 'episodes', 'watched'))
        }
    }
    throw 'Unknown kind'
}

# ---------------------------------------------------------------- TMDB
function Invoke-Tmdb([string]$Path) {
    $key = "$((Get-DashConfig).tmdb.key)"
    if (-not $key) { return $null }
    $req = @{ Uri = "https://api.themoviedb.org/3$Path"; TimeoutSec = 10; Headers = @{ Accept = 'application/json' } }
    # The long "API Read Access Token" goes in a header, the short "API Key" in the address.
    if ($key -like 'eyJ*') { $req.Headers.Authorization = "Bearer $key" }
    else { $req.Uri += $(if ($Path -match '\?') { '&' } else { '?' }) + "api_key=$key" }
    return Invoke-RestMethod @req
}

function Save-TmdbConfig([string]$Key, [bool]$Disconnect, $AutoRatings) {
    $cfg = Get-DashConfig
    if ($null -ne $AutoRatings -and -not $Key -and -not $Disconnect) {
        $r = if ($cfg.ratings) { $cfg.ratings } else { [pscustomobject]@{} }
        Set-Prop $r 'auto' ([bool]$AutoRatings); Set-Prop $cfg 'ratings' $r; Save-DashConfig $cfg
        return $(if ($AutoRatings) { 'Ratings are refreshed every week.' } else { 'Weekly ratings refresh is off.' })
    }
    if ($Disconnect) {
        if ($cfg.PSObject.Properties['tmdb']) { $cfg.PSObject.Properties.Remove('tmdb') }
        Save-DashConfig $cfg
        return 'TMDB key removed.'
    }
    $Key = "$Key".Trim()
    if ($Key -notmatch '^([0-9a-f]{32}|eyJ[A-Za-z0-9_\-\.]{40,1000})$') { throw 'That does not look like a TMDB key: use the "API Key" (32 characters) or the "API Read Access Token" from themoviedb.org > Settings > API.' }
    $old = $cfg.tmdb
    Set-Prop $cfg 'tmdb' ([pscustomobject]@{ key = $Key }); Save-DashConfig $cfg
    try { Invoke-Tmdb '/configuration' | Out-Null }
    catch {
        $code = $_.Exception.Response.StatusCode.value__
        if ($old) { Set-Prop $cfg 'tmdb' $old } else { $cfg.PSObject.Properties.Remove('tmdb') }
        Save-DashConfig $cfg
        if ($code -eq 401) { throw 'TMDB refused the key. Copy it again from themoviedb.org > Settings > API.' }
        throw "Could not reach TMDB ($($_.Exception.Message)). Is the PC online?"
    }
    return 'TMDB key saved and working.'
}

# ---------------------------------------------------------------- ratings refresh
# Decides the SQL for one title. Existing rows of the same source are updated (Kodi's TMDB scrapers call
# it "themoviedb" for movies and "tmdb" for TV shows); missing sources are added. A title with no rating at
# all gets the new one as its main rating. Values: @{ imdb = @(7.4, 1234); tmdb = @(7.1, 800) }.
function Get-RatingStatements([string]$Db, [string]$MediaType, [int]$Id, $Existing, [hashtable]$Values, [bool]$HasDefault) {
    $sql = @(); $changed = 0
    foreach ($src in @($Values.Keys | Sort-Object)) {
        $val = [double]$Values[$src][0]; $votes = [long]$Values[$src][1]
        if ($val -le 0 -or $val -gt 10 -or $votes -le 0) { continue }
        $names = if ($src -eq 'tmdb') { @('themoviedb', 'tmdb') } else { @($src) }
        $row = @($Existing | Where-Object { $names -contains $_.type }) | Select-Object -First 1
        if ($row) {
            $old = ConvertTo-Num $row.rating
            if ($null -ne $old -and [math]::Abs($old - $val) -lt 0.05 -and [long](ConvertTo-Num $row.votes) -eq $votes) { continue }
            $sql += "UPDATE $Db.rating SET rating = $(Format-Num $val), votes = $votes WHERE rating_id = $([int]$row.id)"
        } else {
            $type = if ($src -eq 'tmdb') { $(if ($MediaType -eq 'movie') { 'themoviedb' } else { 'tmdb' }) } else { $src }
            $sql += "INSERT INTO $Db.rating (media_id, media_type, rating_type, rating, votes) VALUES ($Id, '$MediaType', '$type', $(Format-Num $val), $votes)"
            if (-not $HasDefault) {
                $col = if ($MediaType -eq 'movie') { 'c05' } else { 'c04' }
                $key = if ($MediaType -eq 'movie') { 'idMovie' } else { 'idShow' }
                $sql += "UPDATE $Db.$MediaType SET $col = LAST_INSERT_ID() WHERE $key = $Id"
                $HasDefault = $true
            }
        }
        $changed++
    }
    return [pscustomobject]@{ sql = $sql; changed = $changed }
}

function Get-ArrRatings {
    # Radarr knows IMDb and TMDB ratings for every movie it manages.
    $byTmdb = @{}; $byImdb = @{}
    foreach ($m in @(Invoke-Arr 'radarr' '/api/v3/movie' -TimeoutSec 90)) {
        $v = @{}
        if ($m.ratings.imdb.value) { $v.imdb = @([double]$m.ratings.imdb.value, [long]$m.ratings.imdb.votes) }
        if ($m.ratings.tmdb.value) { $v.tmdb = @([double]$m.ratings.tmdb.value, [long]$m.ratings.tmdb.votes) }
        elseif ($m.ratings.value) { $v.tmdb = @([double]$m.ratings.value, [long]$m.ratings.votes) }   # older Radarr
        if (-not $v.Count) { continue }
        if ($m.tmdbId) { $byTmdb["$($m.tmdbId)"] = $v }
        if ($m.imdbId) { $byImdb["$($m.imdbId)"] = $v }
    }
    return @{ tmdb = $byTmdb; imdb = $byImdb }
}

function Update-Ratings([string]$By = 'PC dashboard') {
    $db = Get-VideoDb
    if (-not $db) { throw 'No library database yet' }
    if ($script:RatingSchemas -notcontains $db.ToLower()) { throw "Ratings refresh is not ready for this Kodi version ($db): nothing was changed." }
    $cols = @(Q "SHOW COLUMNS FROM $db.rating" | ForEach-Object { $_[0] })
    foreach ($c in 'rating_id', 'media_id', 'media_type', 'rating_type', 'rating', 'votes') {
        if ($cols -notcontains $c) { throw "Unexpected Kodi rating table in $db (no $c): nothing was changed." }
    }
    $cfg = Get-DashConfig
    $useRadarr = [bool]($cfg.radarr.url -and $cfg.radarr.key); $useTmdb = [bool]$cfg.tmdb.key
    if (-not $useRadarr -and -not $useTmdb) { throw 'Connect Radarr or add a TMDB key in Settings first.' }

    $existing = @{}
    foreach ($r in (Rows "SELECT media_type, media_id, rating_id, rating_type, rating, votes FROM $db.rating WHERE media_type IN ('movie', 'tvshow')" @('mt', 'mid', 'id', 'type', 'rating', 'votes'))) {
        $k = "$($r.mt):$($r.mid)"; if (-not $existing[$k]) { $existing[$k] = @() }; $existing[$k] += $r
    }
    $ids = @{}
    foreach ($r in (Rows "SELECT media_type, media_id, type, value FROM $db.uniqueid WHERE media_type IN ('movie', 'tvshow')" @('mt', 'mid', 'type', 'value'))) {
        $k = "$($r.mt):$($r.mid)"; if (-not $ids[$k]) { $ids[$k] = @{} }; $ids[$k][$r.type] = $r.value
    }
    $arr = if ($useRadarr) { Get-ArrRatings } else { $null }
    $statements = @(); $movies = 0; $shows = 0; $skipped = 0; $errors = 0

    foreach ($m in (Rows "SELECT idMovie, IFNULL(c05, '') FROM $db.movie" @('id', 'def'))) {
        $k = "movie:$($m.id)"; $u = if ($ids[$k]) { $ids[$k] } else { @{} }
        $v = $null
        if ($arr) { $v = if ($u.tmdb -and $arr.tmdb["$($u.tmdb)"]) { $arr.tmdb["$($u.tmdb)"] } elseif ($u.imdb) { $arr.imdb["$($u.imdb)"] } }
        if (-not $v -and $useTmdb -and $u.tmdb -match '^\d+$') {
            try { $t = Invoke-Tmdb "/movie/$($u.tmdb)"; if ($t.vote_count) { $v = @{ tmdb = @([double]$t.vote_average, [long]$t.vote_count) } } } catch { $errors++ }
        }
        if (-not $v) { $skipped++; continue }
        $hasDef = [bool]($m.def -and @($existing[$k] | Where-Object { $_.id -eq $m.def }))
        $plan = Get-RatingStatements $db 'movie' ([int]$m.id) $existing[$k] $v $hasDef
        if ($plan.changed) { $movies++; $statements += $plan.sql }
    }
    if ($useTmdb) {
        foreach ($s in (Rows "SELECT idShow, IFNULL(c04, '') FROM $db.tvshow" @('id', 'def'))) {
            $k = "tvshow:$($s.id)"; $u = if ($ids[$k]) { $ids[$k] } else { @{} }
            try {
                $tid = $u.tmdb
                if ($tid -notmatch '^\d+$' -and $u.tvdb -match '^\d+$') { $tid = @((Invoke-Tmdb "/find/$($u.tvdb)?external_source=tvdb_id").tv_results)[0].id }
                if ("$tid" -notmatch '^\d+$') { $skipped++; continue }
                $t = Invoke-Tmdb "/tv/$tid"
                if (-not $t.vote_count) { $skipped++; continue }
            } catch { $errors++; continue }
            $hasDef = [bool]($s.def -and @($existing[$k] | Where-Object { $_.id -eq $s.def }))
            $plan = Get-RatingStatements $db 'tvshow' ([int]$s.id) $existing[$k] @{ tmdb = @([double]$t.vote_average, [long]$t.vote_count) } $hasDef
            if ($plan.changed) { $shows++; $statements += $plan.sql }
        }
    }
    # Each title's statements stay together (an INSERT and its LAST_INSERT_ID() update); batches keep the
    # command line short.
    $batch = @()
    foreach ($st in $statements) {
        $batch += $st
        if ($batch.Count -ge 150 -and $st -notlike 'INSERT*') { Q (($batch -join '; ') + ';') | Out-Null; $batch = @() }
    }
    if ($batch) { Q (($batch -join '; ') + ';') | Out-Null }

    $src = @(); if ($useRadarr) { $src += 'Radarr' }; if ($useTmdb) { $src += 'TMDB' }
    $msg = "Ratings refreshed from $($src -join ' and '): $movies movie(s)" + $(if ($useTmdb) { " and $shows TV show(s)" } else { '' }) + ' updated' +
           $(if ($skipped) { ", $skipped not found" } else { '' }) + $(if ($errors) { ", $errors failed" } else { '' }) + '.'
    Q ("INSERT INTO kodi_shared.meta (k, v) VALUES ('ratings_at', '$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')') ON DUPLICATE KEY UPDATE v = VALUES(v)") | Out-Null
    Q ("INSERT INTO kodi_shared.meta (k, v) VALUES ('ratings_result', '$(ConvertTo-SqlText $msg 250)') ON DUPLICATE KEY UPDATE v = VALUES(v)") | Out-Null
    Add-Activity $bin $cnf 'ratings' $msg $By
    return $msg
}

# ---------------------------------------------------------------- demo
function Get-DemoDetail([string]$Kind, [int]$Id) {
    if ($Kind -eq 'tvshow') {
        return [ordered]@{ kind = 'tvshow'; id = $Id; title = 'Reacher'; year = '2022'; genre = 'Action / Crime / Drama'; studio = 'Prime Video'
            plot = 'Jack Reacher, a veteran military police investigator, has just recently entered civilian life. Reacher is a drifter, carrying no phone and the barest of essentials.'
            episodes = 24; watched = 10; added = '2026-11-28'; last = '2026-11-28'; file = 'G:\MEDIA\SERIES\Reacher'; poster = '/logo.png'; fanart = $null; logo = $null
            ratings = @([pscustomobject]@{ source = 'TMDB'; type = 'tmdb'; rating = 8.1; votes = 2610; default = $true })
            ids = @([pscustomobject]@{ type = 'tmdb'; value = '108978' }); cast = @([pscustomobject]@{ name = 'Alan Ritchson'; role = 'Jack Reacher'; thumb = $null })
            seasons = @([pscustomobject]@{ season = '1'; episodes = '8'; watched = '8' }, [pscustomobject]@{ season = '2'; episodes = '8'; watched = '2' }, [pscustomobject]@{ season = '3'; episodes = '8'; watched = '0' }) }
    }
    return [ordered]@{ kind = 'movie'; id = $Id; title = 'Project Hail Mary'; original = ''; year = '2026'; tagline = 'Science saves.'
        plot = 'Science teacher Ryland Grace wakes up on a spaceship light years from home with no recollection of who he is or how he got there.'
        genre = 'Science Fiction / Adventure'; director = 'Phil Lord, Christopher Miller'; runtime = 9360; playcount = 0; last = ''; added = '2026-11-28'
        resume = 0; total = 0; file = 'G:\MEDIA\MOVIES\Project Hail Mary (2026)\Project Hail Mary (2026).mkv'
        trailer = 'https://www.youtube.com/watch?v=m08TxIsFTRI'; poster = '/logo.png'; fanart = $null; logo = $null
        ratings = @([pscustomobject]@{ source = 'IMDb'; type = 'imdb'; rating = 8.4; votes = 151200; default = $false },
                    [pscustomobject]@{ source = 'TMDB'; type = 'themoviedb'; rating = 8.2; votes = 2410; default = $true })
        ids = @([pscustomobject]@{ type = 'imdb'; value = 'tt12042730' }, [pscustomobject]@{ type = 'tmdb'; value = '687163' })
        cast = @([pscustomobject]@{ name = 'Ryan Gosling'; role = 'Ryland Grace'; thumb = $null }, [pscustomobject]@{ name = 'Lionel Boyce'; role = 'Carl'; thumb = $null }) }
}
