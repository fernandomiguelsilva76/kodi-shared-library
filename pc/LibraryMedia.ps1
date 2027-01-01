# Library media for the dashboard: artwork, title details, the ratings refresh (Radarr / TMDB) and the trailer choice.
# Dot-sourced by Start-KodiDashboard.ps1 and Sync-KodiBackups.ps1 (needs Q, Rows, Get-VideoDb, $bin, $cnf
# and DashboardFeatures.ps1). Kodi already scraped everything: this only reads its tables, and the ratings
# refresh only updates or adds rows in its `rating` table. It never deletes anything.

$script:Inv = [Globalization.CultureInfo]::InvariantCulture
$script:ArtExt = @('.jpg', '.jpeg', '.png', '.webp', '.gif', '.tbn')
# Kodi library database versions whose `rating` table this was written for (Kodi 19, 20, 21).
$script:RatingSchemas = @('myvideos119', 'myvideos121', 'myvideos131')
# Trailers, by kind: where Kodi keeps the trailer, the databases this was written for, and where the choices are kept.
$script:TrailerKinds = @{
    movie  = @{ name = 'movie'; table = 'movie'; id = 'idMovie'; col = 'c19'; schemas = $script:RatingSchemas; choices = 'trailer_choice' }
    tvshow = @{ name = 'TV show'; table = 'tvshow'; id = 'idShow'; col = 'c16'; schemas = @('myvideos131'); choices = 'show_trailer_choice' }
}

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
    # Rows gives the whole list as one object: always foreach (or a variable), never a pipe or @(Rows ...).
    return @(foreach ($r in (Rows "SELECT rating_id, rating_type, rating, votes FROM $Db.rating WHERE media_type = '$MediaType' AND media_id = $Id ORDER BY rating_type" @('id', 'type', 'rating', 'votes'))) {
            $v = ConvertTo-Num $r.rating
            [pscustomobject]@{ source = $(if ($script:RatingNames[$r.type]) { $script:RatingNames[$r.type] } else { $r.type }); type = $r.type
                               rating = $(if ($null -ne $v) { [math]::Round($v, 1) } else { $null }); votes = [long](ConvertTo-Num $r.votes); default = ($r.id -eq $DefaultId) } })
}

function Get-TitleArt([string]$Db, [string]$MediaType, [int]$Id) {
    $art = [ordered]@{}
    foreach ($r in (Rows "SELECT type, url FROM $Db.art WHERE media_type = '$MediaType' AND media_id = $Id" @('type', 'url'))) { $art[$r.type] = $r.url }
    return $art
}

function Get-TitleCast([string]$Db, [string]$MediaType, [int]$Id) {
    return @(foreach ($r in (Rows ("SELECT a.name, IFNULL(l.role, ''), IFNULL(t.url, '') FROM $Db.actor_link l JOIN $Db.actor a ON a.actor_id = l.actor_id " +
                   "LEFT JOIN $Db.art t ON t.media_id = a.actor_id AND t.media_type = 'actor' AND t.type = 'thumb' " +
                   "WHERE l.media_type = '$MediaType' AND l.media_id = $Id ORDER BY l.cast_order LIMIT 12") @('name', 'role', 'thumb'))) {
            [pscustomobject]@{ name = $r.name; role = $r.role; thumb = (Convert-ArtUrl $r.thumb 'w185') } })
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
            ids = @(foreach ($r in (Rows "SELECT type, value FROM $db.uniqueid WHERE media_type = 'movie' AND media_id = $Id" @('type', 'value'))) { $r })
            cast = @(Get-TitleCast $db 'movie' $Id)
        }
    }
    if ($Kind -eq 'tvshow') {
        $s = Rows ("SELECT c00, $(SqlFlat 'c01'), IFNULL(LEFT(c05, 4), ''), IFNULL(c08, ''), IFNULL(c14, ''), IFNULL(totalCount, 0), IFNULL(watchedcount, 0), " +
                   "IFNULL(totalSeasons, 0), LEFT(IFNULL(dateAdded, ''), 10), IFNULL(LEFT(lastPlayed, 10), ''), IFNULL(strPath, ''), IFNULL(c04, ''), IFNULL(c16, '') " +
                   "FROM $db.tvshow_view WHERE idShow = $Id") @('title', 'plot', 'year', 'genre', 'studio', 'episodes', 'watched', 'seasons', 'added', 'last', 'path', 'rating_id', 'trailer')
        if (-not $s) { throw 'This TV show is no longer in the library' }
        $s = $s[0]
        $art = Get-TitleArt $db 'tvshow' $Id
        return [ordered]@{
            kind = 'tvshow'; id = $Id; title = $s.title; year = $s.year; plot = $s.plot; genre = $s.genre; studio = $s.studio
            episodes = (Int $s.episodes); watched = (Int $s.watched); added = $s.added; last = $s.last; file = $s.path
            trailer = (Convert-TrailerUrl $s.trailer)
            poster = (Convert-ArtUrl $art['poster'] 'w342'); fanart = (Convert-ArtUrl $art['fanart'] 'w1280'); logo = (Convert-ArtUrl $art['clearlogo'] 'w300')
            ratings = @(Get-TitleRatings $db 'tvshow' $Id $s.rating_id)
            ids = @(foreach ($r in (Rows "SELECT type, value FROM $db.uniqueid WHERE media_type = 'tvshow' AND media_id = $Id" @('type', 'value'))) { $r })
            cast = @(Get-TitleCast $db 'tvshow' $Id)
            seasons = @(foreach ($r in (Rows ("SELECT c12, COUNT(*), SUM(IFNULL(playCount, 0) > 0) FROM $db.episode_view WHERE idShow = $Id " +
                              "GROUP BY c12 ORDER BY CAST(c12 AS UNSIGNED)") @('season', 'episodes', 'watched'))) { $r })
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
        Publish-TmdbKey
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
    Publish-TmdbKey
    return 'TMDB key saved and working.'
}

# The TVs list trailers from TMDB themselves ("Choose trailer" on the TV), so the key is shared with them
# through kodi_shared.meta (readable by the TV account only, on the home network).
function Publish-TmdbKey {
    $key = "$((Get-DashConfig).tmdb.key)"
    if ($key -match '^([0-9a-f]{32}|eyJ[A-Za-z0-9_\-\.]{40,1000})$') {
        Q "INSERT INTO kodi_shared.meta (k, v) VALUES ('tmdb_key', '$key') ON DUPLICATE KEY UPDATE v = VALUES(v)" | Out-Null
    } else {
        Q "DELETE FROM kodi_shared.meta WHERE k = 'tmdb_key'" | Out-Null
    }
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

# ---------------------------------------------------------------- main rating
# Kodi shows one rating per title (movie.c05 / tvshow.c04 point at a row of the rating table). By default the
# PC makes it the IMDb one, or TMDB when there is no IMDb rating (TV shows mostly have only TMDB); "tmdb" is the
# other way round; "scraper" leaves whatever Kodi's scraper chose.
$script:MainRatingChoices = @('imdb', 'tmdb', 'scraper')
function Get-MainRatingPref { $p = "$((Get-DashConfig).ratings.main)"; if ($script:MainRatingChoices -contains $p) { $p } else { 'imdb' } }

function Get-MainRatingSql([string]$Db, [string]$Pref) {
    if ($Pref -eq 'scraper') { return @() }
    $imdb = "MIN(CASE WHEN rating_type = 'imdb' THEN rating_id END)"
    $tmdb = "MIN(CASE WHEN rating_type IN ('themoviedb', 'tmdb') THEN rating_id END)"
    $pick = if ($Pref -eq 'tmdb') { "COALESCE($tmdb, $imdb)" } else { "COALESCE($imdb, $tmdb)" }
    $sql = @()
    foreach ($t in @(@('movie', 'c05', 'idMovie'), @('tvshow', 'c04', 'idShow'))) {
        $sql += "UPDATE $Db.$($t[0]) x JOIN (SELECT media_id, $pick AS rid FROM $Db.rating WHERE media_type = '$($t[0])' GROUP BY media_id) p " +
                "ON p.media_id = x.$($t[2]) SET x.$($t[1]) = p.rid WHERE p.rid IS NOT NULL AND IFNULL(x.$($t[1]), '') <> CAST(p.rid AS CHAR)"
    }
    return $sql
}

# Returns how many titles changed their main rating.
function Set-MainRatings([string]$Pref = (Get-MainRatingPref)) {
    $db = Get-VideoDb
    if (-not $db -or $script:RatingSchemas -notcontains $db.ToLower()) { return 0 }
    $n = 0
    foreach ($st in (Get-MainRatingSql $db $Pref)) { $r = Q "$st; SELECT ROW_COUNT();"; if ($r) { $n += [int]$r[-1][0] } }
    return $n
}

function Save-MainRating([string]$Pref) {
    if ($script:MainRatingChoices -notcontains $Pref) { throw "Unknown choice '$Pref'" }
    $cfg = Get-DashConfig
    $r = if ($cfg.ratings) { $cfg.ratings } else { [pscustomobject]@{} }
    Set-Prop $r 'main' $Pref; Set-Prop $cfg 'ratings' $r; Save-DashConfig $cfg
    if ($Pref -eq 'scraper') { return 'Kodi keeps the rating its scraper chose for new titles (the ones already changed stay as they are).' }
    $n = Set-MainRatings $Pref
    $name = if ($Pref -eq 'tmdb') { 'TMDB' } else { 'IMDb' }
    return "Kodi now shows the $name rating ($n title(s) changed). Refresh ratings adds it where it is missing."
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
    $cols = @(foreach ($r in (Q "SHOW COLUMNS FROM $db.rating")) { $r[0] })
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
    Set-MainRatings | Out-Null

    $src = @(); if ($useRadarr) { $src += 'Radarr' }; if ($useTmdb) { $src += 'TMDB' }
    $msg = "Ratings refreshed from $($src -join ' and '): $movies movie(s)" + $(if ($useTmdb) { " and $shows TV show(s)" } else { '' }) + ' updated' +
           $(if ($skipped) { ", $skipped not found" } else { '' }) + $(if ($errors) { ", $errors failed" } else { '' }) + '.'
    Q ("INSERT INTO kodi_shared.meta (k, v) VALUES ('ratings_at', '$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')') ON DUPLICATE KEY UPDATE v = VALUES(v)") | Out-Null
    Q ("INSERT INTO kodi_shared.meta (k, v) VALUES ('ratings_result', '$(ConvertTo-SqlText $msg 250)') ON DUPLICATE KEY UPDATE v = VALUES(v)") | Out-Null
    Add-Activity $bin $cnf 'ratings' $msg $By
    return $msg
}

# ---------------------------------------------------------------- trailers
# The title's TMDB id: from the library, or found through its IMDb (or, for a TV show, TheTVDB) id.
function Get-TitleTmdbId([string]$Db, [string]$Kind, [int]$Id) {
    $u = @{}
    foreach ($r in (Rows "SELECT type, value FROM $Db.uniqueid WHERE media_type = '$Kind' AND media_id = $Id" @('type', 'value'))) { $u[$r.type] = $r.value }
    if ("$($u.tmdb)" -match '^\d+$') { return $u.tmdb }
    $other = @()
    if ("$($u.imdb)" -match '^tt\d+$') { $other += "/find/$($u.imdb)?external_source=imdb_id" }
    if ($Kind -eq 'tvshow' -and "$($u.tvdb)" -match '^\d+$') { $other += "/find/$($u.tvdb)?external_source=tvdb_id" }
    foreach ($path in $other) {
        $r = Invoke-Tmdb $path
        $found = @($(if ($Kind -eq 'tvshow') { $r.tv_results } else { $r.movie_results }))
        if ($found -and "$($found[0].id)" -match '^\d+$') { return "$($found[0].id)" }
    }
    return $null
}

# TMDB videos -> the YouTube ones worth offering: the current trailer first, then trailers before teasers,
# official ones first, English then Portuguese, best quality, newest.
$script:VideoTypes = @('Trailer', 'Teaser', 'Clip', 'Featurette')
function Select-TrailerOptions($Videos, [string]$CurrentKey) {
    $lang = @{ en = 0; pt = 1 }
    return @(@($Videos) | Where-Object { $_ -and $_.site -eq 'YouTube' -and "$($_.key)" -match $script:YtKey -and $script:VideoTypes -contains $_.type } |
        Sort-Object @{ Expression = { $_.key -ne $CurrentKey } }, @{ Expression = { [array]::IndexOf($script:VideoTypes, $_.type) } },
                    @{ Expression = { -not $_.official } }, @{ Expression = { $l = "$($_.iso_639_1)"; if ($lang.ContainsKey($l)) { $lang[$l] } else { 2 } } },
                    @{ Expression = { [int]$_.size }; Descending = $true }, @{ Expression = { "$($_.published_at)" }; Descending = $true } |
        Select-Object -First 30 | ForEach-Object {
            $pub = "$($_.published_at)"
            [pscustomobject]@{ key = $_.key; name = "$($_.name)"; type = $_.type; lang = "$($_.iso_639_1)"; official = [bool]$_.official
                               size = [int]$_.size; published = $pub.Substring(0, [math]::Min(10, $pub.Length)); current = ($_.key -eq $CurrentKey) } })
}

# The videos TMDB has for the title. Many shows have none of their own: then the ones of their seasons are offered.
$script:MaxTrailerSeasons = 10
function Get-TmdbTrailers([string]$Kind, [string]$Tmdb, [string]$CurrentKey) {
    $lang = 'include_video_language=en,pt,null'
    if ($Kind -ne 'tvshow') { return Select-TrailerOptions (Invoke-Tmdb "/movie/$Tmdb/videos?$lang").results $CurrentKey }
    $options = @(Select-TrailerOptions (Invoke-Tmdb "/tv/$Tmdb/videos?$lang").results $CurrentKey)
    if ($options.Count) { return $options }
    $videos = @()
    $seasons = @((Invoke-Tmdb "/tv/$Tmdb").seasons | Where-Object { $_ -and [int]$_.season_number -gt 0 } | Select-Object -First $script:MaxTrailerSeasons)
    foreach ($season in $seasons) {
        $n = [int]$season.season_number
        foreach ($v in @((Invoke-Tmdb "/tv/$Tmdb/season/$n/videos?$lang").results)) {
            if ($v) { $v.name = "Season ${n}: $($v.name)"; $videos += $v }
        }
    }
    return Select-TrailerOptions $videos $CurrentKey
}

# ---------------------------------------------------------------- trailers blocked in this country
# What YouTube's own page uses, without a key. It is not an official API: whatever fails counts as "not known", and a
# video is only called blocked when YouTube gives its list of countries and this one is not there.
$script:YouTubeCountry = $null
function Get-YouTubeCountry {
    if (-not $script:YouTubeCountry) {
        try {
            $r = Invoke-WebRequest -Uri 'https://www.youtube.com/sw.js_data' -UseBasicParsing -TimeoutSec 8
            $text = $(if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" })
            if ($text -match '"yt\.sw\.adr",null,\[\[\["[^"]*","([A-Z]{2})"') { $script:YouTubeCountry = $Matches[1] }
        } catch { }
    }
    return $script:YouTubeCountry
}

function Get-CountryName([string]$Code) { try { return ([Globalization.RegionInfo]$Code).EnglishName } catch { return 'your country' } }

# The countries each video can be played in (@() when YouTube answers without them). Videos it did not answer for are
# left out. Asked 8 at a time.
function Get-YouTubeCountries([string[]]$Keys) {
    $found = @{}
    $Keys = @($Keys | Where-Object { $_ -match $script:YtKey } | Select-Object -Unique)
    if (-not $Keys.Count) { return $found }
    $client = $null
    try {
        Add-Type -AssemblyName System.Net.Http
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $url = 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false'
        [Net.ServicePointManager]::FindServicePoint([uri]$url).ConnectionLimit = 8
        $client = New-Object Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromSeconds(10)
        $client.DefaultRequestHeaders.Add('User-Agent', 'Mozilla/5.0')
        $asked = @(foreach ($key in $Keys) {
            $body = @{ videoId = $key; context = @{ client = @{ clientName = 'WEB'; clientVersion = '2.20261201.00.00'; hl = 'en' } } } | ConvertTo-Json -Depth 5 -Compress
            @{ key = $key; task = $client.PostAsync($url, (New-Object Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json'))) }
        })
        foreach ($a in $asked) {
            try {
                $answer = $a.task.GetAwaiter().GetResult()
                if (-not $answer.IsSuccessStatusCode) { continue }
                $data = $answer.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
                if (-not $data.playabilityStatus) { continue }
                $found[$a.key] = @($data.microformat.playerMicroformatRenderer.availableCountries | Where-Object { $_ })
            } catch { }
        }
    } catch { }
    finally { if ($client) { $client.Dispose() } }
    return $found
}

# Marks the videos that do not play in this country and moves them to the end.
function Set-BlockedOptions($Options) {
    $Options = @($Options | Where-Object { $_ })
    $country = $(if ($Options.Count) { Get-YouTubeCountry })
    $known = $(if ($country) { Get-YouTubeCountries @($Options | ForEach-Object { $_.key }) } else { @{} })
    foreach ($o in $Options) {
        $c = @($known[$o.key] | Where-Object { $_ })
        $o | Add-Member -NotePropertyName blocked -NotePropertyValue ([bool]($c.Count -and $c -notcontains $country)) -Force
    }
    return @(@($Options | Where-Object { -not $_.blocked }) + @($Options | Where-Object { $_.blocked }))
}

# Searching YouTube, for the titles whose trailers on TMDB are all blocked or missing. The user always chooses: a search
# also brings other movies, reviews and recaps. Same rules as the add-on (trailers.py).
function ConvertTo-PlainWords([string]$Text) {
    $plain = $Text.Normalize([Text.NormalizationForm]::FormKD) -replace '\p{M}', ''
    return ' ' + (@([regex]::Matches($plain.ToLowerInvariant(), '\w+') | ForEach-Object { $_.Value }) -join ' ') + ' '
}
function Invoke-YouTubeSearch([string]$Query) {
    $body = @{ query = $Query; params = 'EgIQAQ=='; context = @{ client = @{ clientName = 'WEB'; clientVersion = '2.20261201.00.00'; hl = 'en' } } } | ConvertTo-Json -Depth 5 -Compress
    return Invoke-RestMethod -Uri 'https://www.youtube.com/youtubei/v1/search?prettyPrint=false' -Method Post -TimeoutSec 15 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
}
function Select-SearchOptions($Answer, [string]$Title, [string]$CurrentKey) {
    $words = ConvertTo-PlainWords $Title
    $found = @(foreach ($section in @($Answer.contents.twoColumnSearchResultsRenderer.primaryContents.sectionListRenderer.contents)) {
        foreach ($item in @($section.itemSectionRenderer.contents)) {
            $v = $item.videoRenderer
            if (-not $v -or "$($v.videoId)" -notmatch $script:YtKey) { continue }
            $length = "$($v.lengthText.simpleText)"; $seconds = 0
            foreach ($part in $length.Split(':')) { $seconds = $seconds * 60 + (Int $part) }
            if ($seconds -lt 15 -or $seconds -gt 600) { continue }
            $name = @($v.title.runs | ForEach-Object { $_.text }) -join ''
            [pscustomobject]@{ key = "$($v.videoId)"; name = $name; channel = (@($v.ownerText.runs | ForEach-Object { $_.text }) -join ''); length = $length
                               published = "$($v.publishedTimeText.simpleText)"; current = ($v.videoId -eq $CurrentKey); match = (ConvertTo-PlainWords $name).Contains($words) }
        }
    })
    # The ones with the title in their name first, in YouTube's order.
    return @(@($found | Where-Object { $_.match }) + @($found | Where-Object { -not $_.match }) | Select-Object -First 15 -Property * -ExcludeProperty match)
}
function Find-YouTubeTrailers([string]$Kind, [int]$Id) {
    $k = $script:TrailerKinds[$Kind]
    if (-not $k) { throw 'Unknown kind' }
    $db = Get-VideoDb
    if (-not $db) { throw 'No library database yet' }
    $year = $(if ($Kind -eq 'tvshow') { 'c05' } else { 'premiered' })
    $m = Rows "SELECT c00, IFNULL(LEFT($year, 4), ''), IFNULL($($k.col), '') FROM $db.$($k.table)_view WHERE $($k.id) = $Id" @('title', 'year', 'trailer')
    if (-not $m) { throw "This $($k.name) is no longer in the library" }
    $current = Get-YouTubeKey $m[0].trailer
    try { $answer = Invoke-YouTubeSearch ("$($m[0].title)$(if ($m[0].year) { " ($($m[0].year))" }) trailer") }
    catch { throw "YouTube did not answer the search. Try again later. ($($_.Exception.Message))" }
    $options = @(Set-BlockedOptions (Select-SearchOptions $answer $m[0].title $current))
    return [ordered]@{ ready = $true; current = $current; options = $options; country = (Get-CountryName $script:YouTubeCountry)
                       message = $(if ($options.Count) { '' } else { "YouTube found no trailers for this $($k.name)." }) }
}

# PC agent: Kodi's scraper takes the first trailer TMDB has, even one that does not play in this country. Each of
# those is replaced by the first of the list that does, for every TV. A trailer the user chose is never replaced.
# What YouTube said is kept in a file for a week (a day when there was nothing to replace it with).
$script:AutoTrailerBy = 'PC agent (automatic)'
$script:TrailerCheckFile = Join-Path $script:KslRoot 'youtube-countries.json'
function Read-TrailerChecks([string]$Country) {
    $checks = @{}
    try {
        $saved = Get-Content -LiteralPath $script:TrailerCheckFile -Raw -ErrorAction Stop | ConvertFrom-Json
        $oldest = (Get-Date).AddDays(-7).ToString('yyyy-MM-dd')
        if ($saved.country -eq $Country) {
            foreach ($p in $saved.videos.PSObject.Properties) {
                if ("$($p.Value.at)" -gt $oldest) { $checks[$p.Name] = @{ blocked = [bool]$p.Value.blocked; at = "$($p.Value.at)"; tried = "$($p.Value.tried)" } }
            }
        }
    } catch { }
    return $checks
}
function Save-TrailerChecks([string]$Country, [hashtable]$Checks) {
    [IO.File]::WriteAllText($script:TrailerCheckFile, (@{ country = $Country; videos = $Checks } | ConvertTo-Json -Depth 4 -Compress))
}
function Test-UserTrailer([string]$Kind, [string]$Tmdb) {
    $by = @(foreach ($r in (Q "SELECT chosen_by FROM kodi_shared.$($script:TrailerKinds[$Kind].choices) WHERE tmdb_id = '$Tmdb'")) { "$($r[0])" })
    return [bool]($by.Count -and $by[0] -ne $script:AutoTrailerBy)
}
function Update-BlockedTrailers([string]$Kind, [int]$MaxChecks = 60, [int]$MaxReplaced = 10) {
    $k = $script:TrailerKinds[$Kind]
    $db = Get-VideoDb
    if (-not $db -or $k.schemas -notcontains $db.ToLower() -or -not (Get-DashConfig).tmdb.key -or -not (Test-TrailerTable $k.choices)) { return 0 }
    # foreach, not a pipe: Rows gives the whole list as one object.
    $titles = @(foreach ($r in (Rows "SELECT $($k.id), $($k.col) FROM $db.$($k.table) WHERE $($k.col) LIKE '%youtube%'" @('id', 'trailer'))) {
        $key = Get-YouTubeKey $r.trailer
        if ($key) { [pscustomobject]@{ id = [int]$r.id; key = $key } }
    })
    if (-not $titles.Count) { return 0 }
    $country = Get-YouTubeCountry
    if (-not $country) { return 0 }
    $today = Get-Date -Format 'yyyy-MM-dd'
    $checks = Read-TrailerChecks $country
    $new = @($titles | Where-Object { -not $checks.ContainsKey($_.key) } | ForEach-Object { $_.key } | Select-Object -Unique -First $MaxChecks)
    $known = Get-YouTubeCountries $new
    foreach ($key in $known.Keys) {
        $c = @($known[$key])
        $checks[$key] = @{ blocked = [bool]($c.Count -and $c -notcontains $country); at = $today; tried = '' }
    }
    $done = 0; $looked = 0
    try {
        foreach ($t in $titles) {
            $check = $checks[$t.key]
            if (-not $check -or -not $check.blocked -or $check.tried -eq $today) { continue }
            if ($looked -ge $MaxReplaced) { break }
            $looked++
            $check.tried = $today
            $tmdb = Get-TitleTmdbId $db $Kind $t.id
            if (-not $tmdb -or (Test-UserTrailer $Kind $tmdb)) { continue }
            $options = @(Get-TmdbTrailers $Kind $tmdb '' | Where-Object { $_.key -ne $t.key })
            $plays = Get-YouTubeCountries @($options | ForEach-Object { $_.key })
            $pick = @($options | Where-Object { @($plays[$_.key]) -contains $country }) | Select-Object -First 1
            # Asked again: someone may have chosen one meanwhile.
            if (-not $pick -or (Test-UserTrailer $Kind $tmdb)) { continue }
            Set-TitleTrailer $Kind $t.id $pick.key $script:AutoTrailerBy | Out-Null
            $check.tried = ''     # a library refresh may bring the blocked one back
            $done++
        }
    } finally { Save-TrailerChecks $country $checks }
    return $done
}

function Get-TrailerOptions([string]$Kind, [int]$Id) {
    $k = $script:TrailerKinds[$Kind]
    if (-not $k) { throw 'Unknown kind' }
    $db = Get-VideoDb
    if (-not $db) { throw 'No library database yet' }
    $m = Rows "SELECT IFNULL($($k.col), '') FROM $db.$($k.table) WHERE $($k.id) = $Id" @('trailer')
    if (-not $m) { throw "This $($k.name) is no longer in the library" }
    $current = Get-YouTubeKey $m[0].trailer
    if (-not (Get-DashConfig).tmdb.key) {
        return [ordered]@{ ready = $false; current = $current; options = @()
                           message = "Add your TMDB key in Settings (TMDB and ratings) to see the trailers available for this $($k.name)." }
    }
    $tmdb = Get-TitleTmdbId $db $Kind $Id
    if (-not $tmdb) { return [ordered]@{ ready = $false; current = $current; options = @(); message = "This $($k.name) has no TMDB or IMDb id in the library." } }
    return [ordered]@{ ready = $true; current = $current; options = @(Set-BlockedOptions (Get-TmdbTrailers $Kind $tmdb $current))
                       country = (Get-CountryName $script:YouTubeCountry); message = '' }
}

# Writes the trailer into one .nfo, so a Kodi "refresh" from it keeps the trailer. Only well-formed files with the
# title's own data (<movie> or <tvshow>) are touched, not the ones with just an address. True when it has the trailer.
function Set-NfoFileTrailer([string]$File, [string]$Root, [string]$TrailerPath) {
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { return $false }
    try {
        $doc = New-Object Xml.XmlDocument
        $doc.PreserveWhitespace = $true
        $doc.Load($File)
        if ($doc.DocumentElement.Name -ne $Root) { return $false }
        $node = $doc.DocumentElement.SelectSingleNode('trailer')
        if (-not $node) { $node = $doc.DocumentElement.AppendChild($doc.CreateElement('trailer')) }
        if ($node.InnerText -ne $TrailerPath) { $node.InnerText = $TrailerPath; $doc.Save($File) }
        return $true
    } catch { return $false }
}

# A movie's .nfo has the name of the video, or is movie.nfo; a show's is tvshow.nfo in its folder. Returns how many.
function Set-NfoTrailer([string]$VideoFile, [string]$TrailerPath) {
    if (-not $VideoFile -or -not (Test-Path -LiteralPath $VideoFile -PathType Leaf)) { return 0 }
    $dir = Split-Path $VideoFile -Parent
    $files = @((Join-Path $dir ([IO.Path]::GetFileNameWithoutExtension($VideoFile) + '.nfo')), (Join-Path $dir 'movie.nfo')) | Select-Object -Unique
    return @($files | Where-Object { Set-NfoFileTrailer $_ 'movie' $TrailerPath }).Count
}
function Set-ShowNfoTrailer([string]$Dir, [string]$TrailerPath) {
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return 0 }
    return [int](Set-NfoFileTrailer (Join-Path $Dir 'tvshow.nfo') 'tvshow' $TrailerPath)
}

function Set-TitleTrailer([string]$Kind, [int]$Id, [string]$Key, [string]$By = 'PC dashboard') {
    $k = $script:TrailerKinds[$Kind]
    if (-not $k) { throw 'Unknown kind' }
    if ($Id -le 0) { throw "Unknown $($k.name)" }
    if ($Key -notmatch $script:YtKey) { throw 'Invalid YouTube video' }
    $db = Get-VideoDb
    if (-not $db) { throw 'No library database yet' }
    if ($k.schemas -notcontains $db.ToLower()) { throw "Choosing trailers is not ready for this Kodi version ($db): nothing was changed." }
    $year, $file = $(if ($Kind -eq 'tvshow') { 'c05', "''" } else { 'premiered', "IFNULL(strFileName, '')" })
    $m = Rows ("SELECT c00, IFNULL(LEFT($year, 4), ''), IFNULL($($k.col), ''), IFNULL(strPath, ''), $file " +
                 "FROM $db.$($k.table)_view WHERE $($k.id) = $Id") @('title', 'year', 'trailer', 'path', 'file')
    if (-not $m) { throw "This $($k.name) is no longer in the library" }
    $m = $m[0]
    $path = Format-TrailerPath $Key $m.trailer
    Q "UPDATE $db.$($k.table) SET $($k.col) = '$path' WHERE $($k.id) = $Id" | Out-Null
    # Remember the choice by TMDB id (it survives the title being removed and added again), so the PC agent can
    # put it back if a Kodi refresh replaces it.
    $tmdb = $null
    try { $tmdb = Get-TitleTmdbId $db $Kind $Id } catch { }
    if ($tmdb) { Save-TrailerChoice $Kind $tmdb $Key $By }
    $local = ConvertTo-LocalPath ($m.path + $m.file) @(Get-Shares)
    $nfo = $(if ($Kind -eq 'tvshow') { Set-ShowNfoTrailer $local $path } else { Set-NfoTrailer $local $path })
    $name = "$($m.title)$(if ($m.year) { " ($($m.year))" })"
    if ($By -eq $script:AutoTrailerBy) { Add-Activity $bin $cnf 'trailer' "Trailer replaced: $name" "the other one is not available in $(Get-CountryName $script:YouTubeCountry)" }
    else { Add-Activity $bin $cnf 'trailer' "Trailer chosen: $name" $By }
    return "Trailer saved for $name. Every TV uses it now" + $(if ($nfo) { ' (also written to its .nfo).' } else { '.' })
}

function Test-TrailerTable([string]$Table = 'trailer_choice') { return [bool](Q "SHOW TABLES FROM kodi_shared LIKE '$Table'") }

# Choices live in kodi_shared.trailer_choice (setup 1.5.4), and show_trailer_choice for TV shows (setup 1.5.91), so
# the TVs can add them too. Setup 1.5.3 kept the movies' in dashboard.json: they are moved to the table the first time.
function Save-TrailerChoice([string]$Kind, [string]$Tmdb, [string]$Key, [string]$By) {
    if ($Tmdb -notmatch '^\d+$' -or $Key -notmatch $script:YtKey) { return }
    $table = $script:TrailerKinds[$Kind].choices
    if (Test-TrailerTable $table) {
        Q ("INSERT INTO kodi_shared.$table (tmdb_id, video_key, chosen_by, chosen_at) VALUES ('$Tmdb', '$Key', '$(ConvertTo-SqlText $By 100)', NOW()) " +
           "ON DUPLICATE KEY UPDATE video_key = VALUES(video_key), chosen_by = VALUES(chosen_by), chosen_at = NOW()") | Out-Null
        return
    }
    if ($Kind -ne 'movie') { return }
    $cfg = Get-DashConfig
    $t = if ($cfg.trailers) { $cfg.trailers } else { [pscustomobject]@{} }
    Set-Prop $t $Tmdb $Key; Set-Prop $cfg 'trailers' $t; Save-DashConfig $cfg
}

function Get-TrailerChoices([string]$Kind = 'movie') {
    $choices = @{}
    $table = $script:TrailerKinds[$Kind].choices
    $hasTable = Test-TrailerTable $table
    $cfg = Get-DashConfig
    if ($Kind -eq 'movie' -and $cfg.trailers) {
        foreach ($p in $cfg.trailers.PSObject.Properties) { $choices[$p.Name] = "$($p.Value)" }
        if ($hasTable) {
            foreach ($k in @($choices.Keys)) {
                if ($k -match '^\d+$' -and $choices[$k] -match $script:YtKey) {
                    Q "INSERT IGNORE INTO kodi_shared.trailer_choice (tmdb_id, video_key, chosen_by, chosen_at) VALUES ('$k', '$($choices[$k])', 'PC dashboard', NOW())" | Out-Null
                }
            }
            $cfg.PSObject.Properties.Remove('trailers'); Save-DashConfig $cfg
            $choices = @{}
        }
    }
    if ($hasTable) { foreach ($r in (Q "SELECT tmdb_id, video_key FROM kodi_shared.$table")) { $choices[$r[0]] = $r[1] } }
    return $choices
}

# PC agent: puts the chosen trailers back if a library refresh replaced them, and keeps the title's .nfo in step
# (a TV cannot write the .nfo; the PC can).
function Restore-ChosenTrailers([string]$Kind = 'movie') {
    $k = $script:TrailerKinds[$Kind]
    $chosen = Get-TrailerChoices $Kind
    if (-not $chosen.Count) { return 0 }
    $db = Get-VideoDb
    if (-not $db -or $k.schemas -notcontains $db.ToLower()) { return 0 }
    $shares = @(Get-Shares)
    $file = $(if ($Kind -eq 'tvshow') { "''" } else { "IFNULL(v.strFileName, '')" })
    $fixed = 0
    foreach ($tmdb in @($chosen.Keys)) {
        $key = "$($chosen[$tmdb])"
        if ($tmdb -notmatch '^\d+$' -or $key -notmatch $script:YtKey) { continue }
        $r = Q ("UPDATE $db.$($k.table) m JOIN $db.uniqueid u ON u.media_id = m.$($k.id) AND u.media_type = '$Kind' AND u.type = 'tmdb' " +
                "SET m.$($k.col) = IF(IFNULL(m.$($k.col), '') LIKE '%action=play_video%', 'plugin://plugin.video.youtube/?action=play_video&videoid=$key', " +
                "'plugin://plugin.video.youtube/play/?video_id=$key') WHERE u.value = '$tmdb' AND LOCATE('$key', IFNULL(m.$($k.col), '')) = 0; SELECT ROW_COUNT();")
        if ($r) { $fixed += [int]$r[-1][0] }
        foreach ($f in (Rows ("SELECT IFNULL(v.$($k.col), ''), IFNULL(v.strPath, ''), $file FROM $db.$($k.table)_view v JOIN $db.uniqueid u " +
                              "ON u.media_id = v.$($k.id) AND u.media_type = '$Kind' AND u.type = 'tmdb' WHERE u.value = '$tmdb'") @('trailer', 'path', 'file'))) {
            if ($f.trailer -notmatch [regex]::Escape($key)) { continue }
            $local = ConvertTo-LocalPath ($f.path + $f.file) $shares
            if ($Kind -eq 'tvshow') { Set-ShowNfoTrailer $local $f.trailer | Out-Null } else { Set-NfoTrailer $local $f.trailer | Out-Null }
        }
    }
    if ($fixed) { Add-Activity $bin $cnf 'trailer' "Chosen trailer put back on $fixed $($k.name)(s) after a library refresh" 'PC agent' }
    return $fixed
}

function Get-DemoTrailerSearch {
    $v = @(@('m08TxIsFTRI', 'Project Hail Mary - Official Trailer', 'Amazon MGM Studios', '2:59', '1 year ago'), @('P0XN3-n-2Lo', 'Project Hail Mary | Final Trailer', 'Amazon MGM Studios', '2:44', '10 months ago'),
           @('QurZzARCihA', 'Honest Trailers | Project Hail Mary', 'Screen Junkies', '8:03', '7 months ago')) |
         ForEach-Object { [pscustomobject]@{ key = $_[0]; name = $_[1]; channel = $_[2]; length = $_[3]; published = $_[4]; current = $false; blocked = $false } }
    return [ordered]@{ ready = $true; current = 'mHC6FzMhBeI'; options = @($v); country = 'Portugal'; message = '' }
}

function Get-DemoTrailers {
    $v = @(@('m08TxIsFTRI', 'Official Trailer', 'Trailer', 'en', $true, 2160, '2025-06-24'), @('KzZf7EJ3W9s', 'Trailer oficial (legendado)', 'Trailer', 'pt', $true, 1080, '2025-06-25'),
           @('mHC6FzMhBeI', 'Official Teaser', 'Teaser', 'en', $true, 1080, '2025-02-10'), @('x1yfGmXWvS8', 'Fan made trailer', 'Trailer', 'en', $false, 1080, '2025-01-02')) |
         ForEach-Object { [pscustomobject]@{ site = 'YouTube'; key = $_[0]; name = $_[1]; type = $_[2]; iso_639_1 = $_[3]; official = $_[4]; size = $_[5]; published_at = $_[6] } }
    $options = @(Select-TrailerOptions $v 'mHC6FzMhBeI')
    foreach ($o in $options) { $o | Add-Member -NotePropertyName blocked -NotePropertyValue ($o.key -eq 'x1yfGmXWvS8') }
    return [ordered]@{ ready = $true; current = 'mHC6FzMhBeI'; options = $options; country = 'Portugal'; message = '' }
}

# ---------------------------------------------------------------- history repair
# Until add-on 1.5.7 the TVs logged an addition at the moment Kodi inserts the still empty row, so movies and
# shows were never logged and episodes read "Show S0?E0?". The PC agent removes those episode entries and adds
# what is missing from the last days, dated when Kodi added it (matched on the cleaned-up name, so nothing is
# added twice).
function Repair-AddedHistory([int]$Days = 14) {
    $db = Get-VideoDb
    if (-not $db -or -not (Q "SHOW TABLES FROM kodi_shared LIKE 'activity'")) { return 0 }
    Q "DELETE FROM kodi_shared.activity WHERE kind = 'added' AND detail = 'episode' AND item LIKE '% S0?E0?%'" | Out-Null
    $known = @{}
    foreach ($r in (Q "SELECT detail, IFNULL(item, '') FROM kodi_shared.activity WHERE kind = 'added' AND ts > NOW() - INTERVAL $($Days + 30) DAY")) {
        $known["$($r[0])|$(ConvertTo-SqlText $r[1] 500)"] = $true
    }
    $recent = Rows ("SELECT 'movie', CONCAT_WS(' ', c00, CONCAT('(', NULLIF(LEFT(premiered, 4), ''), ')')), IFNULL(dateAdded, '') FROM $db.movie_view " +
                    "WHERE dateAdded > NOW() - INTERVAL $Days DAY AND IFNULL(c00, '') <> '' " +
                    "UNION ALL SELECT 'episode', CONCAT(strTitle, ' S', LPAD(c12, 2, '0'), 'E', LPAD(c13, 2, '0'), IF(IFNULL(c00, '') = '', '', CONCAT(' - ', c00))), " +
                    "IFNULL(dateAdded, '') FROM $db.episode_view WHERE dateAdded > NOW() - INTERVAL $Days DAY AND IFNULL(c13, '') <> '' " +
                    "ORDER BY 3") @('kind', 'item', 'ts')
    $values = @()
    foreach ($r in $recent) {
        $item = ConvertTo-SqlText $r.item 500
        $k = "$($r.kind)|$item"
        if (-not $item -or $known[$k] -or "$($r.ts)" -notmatch '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$') { continue }
        $known[$k] = $true
        $values += "('$($r.ts)', 'added', '$item', '$($r.kind)', 'PC (history repair)')"
    }
    for ($i = 0; $i -lt $values.Count; $i += 100) {
        $chunk = $values[$i..([math]::Min($i + 99, $values.Count - 1))]
        Q ("INSERT INTO kodi_shared.activity (ts, kind, item, detail, client) VALUES " + ($chunk -join ', ')) | Out-Null
    }
    return $values.Count
}

# ---------------------------------------------------------------- demo
function Get-DemoDetail([string]$Kind, [int]$Id) {
    if ($Kind -eq 'tvshow') {
        return [ordered]@{ kind = 'tvshow'; id = $Id; title = 'Reacher'; year = '2022'; genre = 'Action / Crime / Drama'; studio = 'Prime Video'
            plot = 'Jack Reacher, a veteran military police investigator, has just recently entered civilian life. Reacher is a drifter, carrying no phone and the barest of essentials.'
            episodes = 24; watched = 10; added = '2026-11-28'; last = '2026-11-28'; file = 'G:\MEDIA\SERIES\Reacher'; poster = '/logo.png'; fanart = $null; logo = $null
            ratings = @([pscustomobject]@{ source = 'TMDB'; type = 'tmdb'; rating = 8.1; votes = 2610; default = $true })
            ids = @([pscustomobject]@{ type = 'tmdb'; value = '108978' }); trailer = 'https://www.youtube.com/watch?v=mHC6FzMhBeI'; cast = @([pscustomobject]@{ name = 'Alan Ritchson'; role = 'Jack Reacher'; thumb = $null })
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
