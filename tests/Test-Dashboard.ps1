#Requires -Version 5.1
<#
.SYNOPSIS
  Validates the PC dashboard data functions in Windows PowerShell 5.1 against a simulated MariaDB and
  Radarr/Sonarr, with 0, 1 and 2 results in every query. Checks that every list the page reads is still a
  JSON list (PowerShell unrolls one-item lists into plain values, which broke the page several times).
  Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Dashboard.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $repo 'pc\common.ps1')

# Load only the function definitions of the dashboard (not its web server loop).
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'pc\Start-KodiDashboard.ps1'), [ref]$null, [ref]$errors)
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    Invoke-Expression $f.Extent.Text
}
. (Join-Path $repo 'pc\DashboardFeatures.ps1')
. (Join-Path $repo 'pc\LibraryMedia.ps1')
. (Join-Path $repo 'pc\LibraryMatch.ps1')
$HistoryKinds = @{ added = "'added'" }
$AppVersion = 'test'
$NotFound = '__ksl_not_found__'
$Demo = $false
$ReadOnlyServer = $false
$Req = [pscustomobject]@{ QueryString = @{ days = '90'; group = 'all'; q = '' } }

# ---------------------------------------------------------------- simulated world
$tmp = Join-Path $env:TEMP ('ksl-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path "$tmp\MEDIA\MOVIES\One (2020)", "$tmp\backups" | Out-Null
'x' | Set-Content "$tmp\MEDIA\MOVIES\One (2020)\One (2020).mkv"
$script:DashConfigFile = Join-Path $tmp 'dashboard.json'
$BackupDir = Join-Path $tmp 'backups'
$script:Rows = 1

# Every query answers $script:Rows rows; each row has enough columns of plausible values.
function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
    if ($Sql -match "^SHOW DATABASES") { return ,@(,@('myvideos131')) }
    if ($Sql -match "^SHOW (TABLES|COLUMNS)") { return ,@(,@('x')) }
    $rows = @()
    # Aggregates (COUNT, SUM) and the single guard_override row always answer exactly one row.
    if ($Sql -match '^SELECT (\(SELECT COUNT|COUNT\(|IFNULL\(SUM|IFNULL\(MAX|IFNULL\(MIN)') { return ,@(,@('1', '1', '1', '1', '1')) }
    if ($Sql -match 'guard_override') { return ,@(,@('', '0', '')) }
    # The right columns for the queries whose values are converted or mapped to files.
    $row = if ($Sql -match '^SELECT idMovie') { @('5', 'One', '2020', '2026-01-01', '300', 'nfs://pc/x/MEDIA/MOVIES/One (2020)/', 'One (2020).mkv') }
           elseif ($Sql -match '^SELECT idShow') { @('7', 'Show', '2026-01-01', '300', 'nfs://pc/x/MEDIA/SERIES/Show/', '10') }
           elseif ($Sql -match "^SELECT 'movie'") { @('movie', 'One (2020)', 'nfs://pc/x/MEDIA/MOVIES/One (2020)/', 'One (2020).mkv', '11') }
           elseif ($Sql -match '^SELECT client, DATE_FORMAT') { @("kodi@192.0.2.$(10 + $script:Rows)", '2026-11-01 10:00', '1', '2') }
           else { @('Title', '2020', '1', '2026-11-01', '120', '600', '2026-11-01 10:00:00', 'nfs://pc/x/MEDIA/MOVIES/One (2020)/', 'One (2020).mkv', '3', 'Drama / Thriller', '7') }
    for ($i = 0; $i -lt $script:Rows; $i++) { $rows += ,$row }
    return ,$rows
}
function Get-ScheduledTask { $null }
function Get-NetIPAddress { param($AddressFamily, $ErrorAction)
    $all = @([pscustomobject]@{ IPAddress = '192.168.1.159'; PrefixOrigin = 'Dhcp' }, [pscustomobject]@{ IPAddress = '10.0.0.5'; PrefixOrigin = 'Manual' })
    $all | Select-Object -First ([math]::Max($script:Rows, 1)) }
# Radarr/Sonarr as Windows PowerShell 5.1 delivers them: a JSON list arrives as ONE object.
function Invoke-RestMethod { param($Uri, $Headers, $TimeoutSec, $Method, $Body, $ContentType)
    $items = @(for ($i = 0; $i -lt $script:Rows; $i++) {
        $img = @([pscustomobject]@{ coverType = 'fanart'; remoteUrl = 'https://image.tmdb.org/t/p/original/f.jpg' }, [pscustomobject]@{ coverType = 'poster'; remoteUrl = "https://image.tmdb.org/t/p/original/p$i.jpg" })
        [pscustomobject]@{ title = "T$i"; year = 2025; images = $img; digitalRelease = '2026-12-05T00:00:00Z'; hasFile = $false; id = $i + 1; monitored = $true; isAvailable = ($i -ne 1); added = '2026-11-20T10:00:00Z'; movieId = $(if ($i -eq 1) { 1 } else { 99 })
                           series = [pscustomobject]@{ title = "S$i"; images = @([pscustomobject]@{ coverType = 'poster'; remoteUrl = "https://artworks.thetvdb.com/s$i.jpg" }) }; seasonNumber = 1; episodeNumber = $i + 1; airDateUtc = '2026-12-01T09:00:00Z'
                           movie = [pscustomobject]@{ title = "M$i"; year = 2025; images = $img }; episode = [pscustomobject]@{ seasonNumber = 1; episodeNumber = 2 }
                           status = 'downloading'; trackedDownloadState = 'downloading'; size = 100; sizeleft = 40; timeleft = '00:10:00' } })
    if ($Uri -match '/queue') { return [pscustomobject]@{ records = $items } }
    Write-Output -NoEnumerate $items
}
[IO.File]::WriteAllText($script:DashConfigFile, (@{ shares = @("$tmp\MEDIA"); radarr = @{ url = 'http://r'; key = ('a' * 32) }; sonarr = @{ url = 'http://s'; key = ('b' * 32) } } | ConvertTo-Json -Depth 4))

# ---------------------------------------------------------------- checks
$fail = 0
function Assert-List($json, [string]$path, [string]$label) {
    $node = $json
    foreach ($p in $path.Split('.')) { if ($null -eq $node) { break }; $node = $node.$p }
    $raw = ConvertTo-Json -InputObject $node -Depth 6 -Compress
    if ($raw -notmatch '^\[') { Write-Host "FAIL $label $path is not a list: $($raw.Substring(0, [math]::Min(80, $raw.Length)))"; $script:fail++ }
}

# New version check: version comparison, and a failed check (no GitHub here) answers without throwing.
foreach ($t in @(@('1.5.20', '1.5.19', $true), @('v1.6.0', '1.5.19', $true), @('1.5.19', '1.5.19', $false), @('1.5.9', '1.5.19', $false), @('1.6.0', 'dev', $false))) {
    if ((Test-NewerVersion $t[0] $t[1]) -ne $t[2]) { Write-Host "FAIL Test-NewerVersion $($t[0]) vs $($t[1])"; $fail++ }
}
# Notes of every version since the installed one, newest first; drafts, pre-releases and odd tags left out.
$gh = @([pscustomobject]@{ tag_name = 'v1.5.32'; body = "- Posters`r`n- Copy"; published_at = '2026-12-04T15:00:00Z'; assets = @([pscustomobject]@{ name = 'KodiSharedLibrary-Setup-1.5.32.exe' }) },
        [pscustomobject]@{ tag_name = 'v1.5.33'; body = 'Front'; published_at = '2026-12-04T16:00:00Z'; assets = @() },
        [pscustomobject]@{ tag_name = 'v1.5.31'; body = 'No Enter'; published_at = '2026-12-04T14:00:00Z'; assets = @() },
        [pscustomobject]@{ tag_name = 'v1.5.30'; body = 'Redesign'; published_at = '2026-12-04T12:00:00Z'; assets = @() },
        [pscustomobject]@{ tag_name = 'v1.6.0'; body = 'Draft'; draft = $true; assets = @() },
        [pscustomobject]@{ tag_name = 'nightly'; body = 'x'; assets = @() })
$rel = ConvertFrom-GitHubReleases $gh
$chg = Get-ChangesSince $rel '1.5.30'
if ($rel.Count -ne 4 -or $rel[0].version -ne '1.5.33' -or $rel[0].file -or $rel[1].file -ne 'KodiSharedLibrary-Setup-1.5.32.exe' -or
    $chg.Count -ne 3 -or $chg[0].version -ne '1.5.33' -or $chg[2].version -ne '1.5.31' -or ($chg[1].notes -join '|') -ne 'Posters|Copy' -or
    (Get-ChangesSince $rel '1.5.33').Count -ne 0) {
    Write-Host "FAIL release notes since the installed version: $(ConvertTo-Json $chg -Compress -Depth 4)"; $fail++
}
# Only the releases with a PC setup are offered (an add-on-only version has nothing to install on the PC).
$pcRel = Select-SetupReleases $rel
if ($pcRel.Count -ne 1 -or $pcRel[0].version -ne '1.5.32' -or (Get-ChangesSince $pcRel '1.5.30').Count -ne 1) {
    Write-Host "FAIL only releases with a setup: $(ConvertTo-Json $pcRel -Compress -Depth 4)"; $fail++
}
$up = Get-Data '/api/update' $Req
if (-not $up -or $up.current -ne 'test' -or $up.available) { Write-Host "FAIL /api/update without GitHub: $(ConvertTo-Json $up -Compress)"; $fail++ }
$ReadOnlyServer = $true
if ((Get-Data '/api/update' $Req) -ne $NotFound) { Write-Host 'FAIL /api/update must not exist on the phone'; $fail++ }
$ReadOnlyServer = $false

# Genres: a show counts once per genre however many episodes were watched (also when the library and the history both
# have it), a movie once even when watched again, and shows and movies are apart.
$realQuery = ${function:Invoke-MariaQuery}
function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
    if ($Sql -notmatch 'INTERVAL 12 MONTH') { Write-Host "FAIL genres without the 12 months: $Sql"; $script:fail++ }
    if ($Sql -match 'kodi_shared\.activity') {
        return ,@(@('episode', 'Long Show S01E01 - Pilot', 'Drama / Crime'), @('episode', 'Long Show S01E02 - S02E03 again', 'Drama / Crime'), @('episode', 'Long Show S02E10', 'Drama'),
                  @('episode', 'Other S0?E0?', 'Drama'), @('movie', 'Film (2020)', 'Horror / Drama'), @('movie', 'Film (2020)', 'Horror'), @('movie', 'Second (2021)', 'Horror'))
    }
    return ,@(@('episode', 'Long Show', 'Drama'), @('movie', 'Film (2020)', 'Horror'), @('movie', 'Old (1999)', 'Comedy'))
}
$gn = Get-WatchedGenres 'myvideos131' '2026-12-01' $true
$got = (@($gn.shows | ForEach-Object { "$($_.genre)=$($_.count)" }) -join ',') + '|' + (@($gn.movies | ForEach-Object { "$($_.genre)=$($_.count)" }) -join ',')
if ($got -ne 'Drama=2,Crime=1|Horror=2,Comedy=1,Drama=1') { Write-Host "FAIL watched genres: $got"; $fail++ }
${function:Invoke-MariaQuery} = $realQuery

foreach ($n in 0, 1, 2) {
    $script:Rows = $n
    $label = "[$n rows]"
    $ov = ConvertTo-Json -InputObject (Get-Overview) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'in_progress', 'clients', 'tasks', 'sources', 'guard.limits', 'guard.recent', 'backups.copies') { Assert-List $ov $p "overview $label" }
    $st = ConvertTo-Json -InputObject (Get-Stats) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'added', 'watched', 'by_tv', 'old_addresses', 'tvs', 'genres.shows', 'genres.movies', 'waiting') { Assert-List $st $p "stats $label" }
    $hl = ConvertTo-Json -InputObject (Get-Health) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'missing', 'duplicates', 'no_subtitles', 'not_in_library', 'shares') { Assert-List $hl $p "health $label" }
    $ar = ConvertTo-Json -InputObject (Get-ArrOverview) -Depth 6 | ConvertFrom-Json
    if ($ar.radarr.error -or $ar.sonarr.error) { Write-Host "FAIL arr $label error: $($ar.radarr.error) $($ar.sonarr.error)"; $fail++ }
    foreach ($p in 'radarr.upcoming', 'radarr.queue', 'radarr.waiting', 'sonarr.upcoming', 'sonarr.queue') { Assert-List $ar $p "arr $label" }
    if ($n -ge 1 -and $ar.sonarr.upcoming[0].title -notmatch '^S0 S01E01') { Write-Host "FAIL arr $label sonarr title: $($ar.sonarr.upcoming[0].title)"; $fail++ }
    if ($n -ge 1 -and -not (@($ar.radarr.upcoming | ForEach-Object title) -contains 'T0 (2025)')) { Write-Host "FAIL arr $label radarr titles: $(@($ar.radarr.upcoming | ForEach-Object title) -join ', ')"; $fail++ }
    # Waiting for download: monitored movies without a file, except one being downloaded (with 2 rows the 2nd queue
    # record is movie 1) and unreleased ones already in Coming soon (T1): with 2 rows nothing is left.
    $wt = @($ar.radarr.waiting | ForEach-Object { "$($_.title)|$($_.released)" }) -join ','
    if ($wt -ne @('', 'T0 (2025)|True', '')[$n]) { Write-Host "FAIL arr $label waiting: $wt"; $fail++ }
    # Posters: the poster (not the fanart), TMDB in the small size; Sonarr's from the series.
    if ($n -ge 1 -and (($n -eq 1 -and $ar.radarr.waiting[0].poster -ne 'https://image.tmdb.org/t/p/w92/p0.jpg') -or $ar.radarr.queue[0].poster -ne 'https://image.tmdb.org/t/p/w92/p0.jpg' -or
                       $ar.sonarr.upcoming[0].poster -ne 'https://artworks.thetvdb.com/s0.jpg' -or $ar.sonarr.queue[0].poster -ne 'https://artworks.thetvdb.com/s0.jpg')) {
        Write-Host "FAIL arr $label posters: $($ar.radarr.waiting[0].poster) $($ar.radarr.queue[0].poster) $($ar.sonarr.upcoming[0].poster)"; $fail++ }
    if (@($ar.radarr.upcoming).Count -ne $n -or @($ar.sonarr.upcoming).Count -ne $n) { Write-Host "FAIL arr $label expected $n upcoming items"; $fail++ }
    $cf = ConvertTo-Json -InputObject (Get-PublicConfig) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'shares', 'phone.urls') { Assert-List $cf $p "config $label" }
    # The endpoints exactly as the browser calls them (Get-Data is what the web server sends back).
    foreach ($ep in '/api/movies', '/api/tvshows', '/api/history', '/api/cleanup') {
        $data = Get-Data $ep $Req
        if ($data -is [string] -and $data -eq $NotFound) { Write-Host "FAIL $ep $label answered 'not found'"; $fail++; continue }
        $raw = ConvertTo-Json -InputObject $data -Depth 6 -Compress
        if ($raw -notmatch '^\[') { Write-Host "FAIL $ep $label is not a list: $($raw.Substring(0, [math]::Min(60, $raw.Length)))"; $fail++ }
    }
    foreach ($ep in '/api/overview', '/api/stats', '/api/health', '/api/arr', '/api/config') {
        $data = Get-Data $ep $Req
        if ($data -is [string] -and $data -eq $NotFound) { Write-Host "FAIL $ep $label answered 'not found'"; $fail++ }
    }
    if (-not ((Get-Data '/api/nope' $Req) -eq $NotFound)) { Write-Host "FAIL unknown endpoint $label should be 'not found'"; $fail++ }
    Write-Host "checked $label"
}
# ---------------------------------------------------------------- library media (artwork, details, ratings)
$script:Rows = 1
foreach ($n in 1, 2) {
    $script:Rows = $n
    foreach ($k in 'movie', 'tvshow') {
        $Req.QueryString = @{ kind = $k; id = '5' }
        $d = Get-Data '/api/title' $Req
        $j = ConvertTo-Json -InputObject $d -Depth 6 | ConvertFrom-Json
        foreach ($p in 'ratings', 'ids', 'cast') { Assert-List $j $p "title $k [$n rows]" }
        if ($k -eq 'tvshow') { Assert-List $j 'seasons' "title tvshow [$n rows]" }
    }
}
foreach ($bad in @(@{ kind = 'movie'; id = 'x' }, @{ kind = 'episode'; id = '1' }, @{ kind = 'movie'; id = '-3' })) {
    $Req.QueryString = $bad
    if ((Get-Data '/api/title' $Req) -ne $NotFound) { Write-Host "FAIL /api/title accepted $($bad.kind) $($bad.id)"; $fail++ }
}
$Req.QueryString = @{ days = '90'; group = 'all'; q = '' }
$cases = @{
    'https://image.tmdb.org/t/p/original/abc.jpg' = 'https://image.tmdb.org/t/p/w92/abc.jpg'
    'image://https%3a%2f%2fimage.tmdb.org%2ft%2fp%2foriginal%2fx.png/' = 'https://image.tmdb.org/t/p/w92/x.png'
    'https://assets.fanart.tv/fanart/movies/1/a.jpg' = 'https://assets.fanart.tv/fanart/movies/1/a.jpg'
}
foreach ($c in $cases.Keys) { $got = Convert-ArtUrl $c 'w92'; if ($got -ne $cases[$c]) { Write-Host "FAIL Convert-ArtUrl $c -> $got"; $fail++ } }
$local = 'nfs://pc/x/MEDIA/MOVIES/One (2020)/poster.jpg'; $got = Convert-ArtUrl $local 'w92'
if ($got -notlike '/api/art?p=*' -or [uri]::UnescapeDataString($got.Substring(11)) -ne $local) { Write-Host "FAIL Convert-ArtUrl local -> $got"; $fail++ }
if ($null -ne (Convert-ArtUrl '' 'w92')) { Write-Host 'FAIL Convert-ArtUrl empty'; $fail++ }
'img' | Set-Content "$tmp\MEDIA\MOVIES\One (2020)\poster.jpg"
'secret' | Set-Content "$tmp\secret.jpg"
'txt' | Set-Content "$tmp\MEDIA\MOVIES\One (2020)\notes.txt"
if (-not (Resolve-ArtFile 'nfs://pc/x/MEDIA/MOVIES/One (2020)/poster.jpg')) { Write-Host 'FAIL Resolve-ArtFile poster'; $fail++ }
foreach ($bad in 'nfs://pc/x/MEDIA/../secret.jpg', 'nfs://pc/x/MEDIA/MOVIES/../../secret.jpg', 'nfs://pc/x/MEDIA/MOVIES/One (2020)/notes.txt', 'nfs://pc/x/OTHER/poster.jpg') {
    if (Resolve-ArtFile $bad) { Write-Host "FAIL Resolve-ArtFile served $bad"; $fail++ }
}
foreach ($t in @(@('plugin://plugin.video.youtube/?action=play_video&videoid=m08TxIsFTRI', 'https://www.youtube.com/watch?v=m08TxIsFTRI'), @('', $null), @('special://x', $null))) {
    if ((Convert-TrailerUrl $t[0]) -ne $t[1]) { Write-Host "FAIL Convert-TrailerUrl $($t[0])"; $fail++ }
}
# Ratings SQL: decimal point whatever the Windows language, update vs add, main rating only when there is none.
$prev = [Threading.Thread]::CurrentThread.CurrentCulture
[Threading.Thread]::CurrentThread.CurrentCulture = 'pt-PT'
try {
    $ex = @([pscustomobject]@{ id = '11'; type = 'themoviedb'; rating = '6.900000'; votes = '100' })
    $p = Get-RatingStatements 'myvideos131' 'movie' 5 $ex @{ imdb = @(7.45, 2000); tmdb = @(7.1, 150) } $true
    $sql = $p.sql -join ' | '
    if ($p.changed -ne 2 -or $sql -notmatch 'VALUES \(5, ''movie'', ''imdb'', 7\.45, 2000\)' -or $sql -notmatch 'SET rating = 7\.1, votes = 150 WHERE rating_id = 11' -or $sql -match 'c05') {
        Write-Host "FAIL ratings SQL: $sql"; $fail++ }
    $p = Get-RatingStatements 'myvideos131' 'movie' 5 $ex @{ tmdb = @(6.9, 100) } $true
    if ($p.changed -ne 0) { Write-Host "FAIL ratings: unchanged rating was rewritten"; $fail++ }
    $p = Get-RatingStatements 'myvideos131' 'tvshow' 9 @() @{ tmdb = @(8.0, 50); imdb = @(0, 0) } $false
    $sql = $p.sql -join ' | '
    if ($p.changed -ne 1 -or $sql -notmatch "'tvshow', 'tmdb', 8\.0, 50" -or $sql -notmatch 'UPDATE myvideos131\.tvshow SET c04 = LAST_INSERT_ID\(\) WHERE idShow = 9') { Write-Host "FAIL tv ratings SQL: $sql"; $fail++ }
} finally { [Threading.Thread]::CurrentThread.CurrentCulture = $prev }
# Real query results: Q hands back the whole list of rows as one object (several databases, several columns).
& {
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos119'), ,@('myvideos131')) }
        if ($Sql -match '^SHOW COLUMNS') { return ,@(@('rating_id', 'int(11)'), @('media_id', 'int(11)'), @('media_type', 'text'), @('rating_type', 'text'), @('rating', 'float'), @('votes', 'int(11)')) }
        if ($Sql -match 'ROW_COUNT') { return ,@(,@('3')) }
        return ,@()
    }
    if ((Get-VideoDb) -ne 'myvideos131') { Write-Host "FAIL Get-VideoDb with two databases: $(Get-VideoDb)"; $script:fail++ }
    try { Update-Ratings 'test' | Out-Null } catch {
        if ($_.Exception.Message -notmatch 'Connect Radarr') { Write-Host "FAIL Update-Ratings column check: $($_.Exception.Message)"; $script:fail++ } }
    if ((Set-MainRatings 'imdb') -ne 6) { Write-Host 'FAIL Set-MainRatings count'; $script:fail++ }
}
# Main rating: IMDb first by default, TMDB first on request, nothing for "scraper"; only titles that change.
$ms = Get-MainRatingSql 'myvideos131' 'imdb'
if ($ms.Count -ne 2 -or $ms[0] -notmatch "COALESCE\(MIN\(CASE WHEN rating_type = 'imdb'" -or $ms[0] -notmatch 'SET x\.c05 = p\.rid' -or
    $ms[1] -notmatch 'UPDATE myvideos131\.tvshow x' -or $ms[1] -notmatch 'x\.c04' -or $ms[0] -notmatch "<> CAST\(p\.rid AS CHAR\)") { Write-Host "FAIL main rating SQL: $($ms -join ' | ')"; $fail++ }
if ((Get-MainRatingSql 'myvideos131' 'tmdb')[0] -notmatch "COALESCE\(MIN\(CASE WHEN rating_type IN \('themoviedb', 'tmdb'\)") { Write-Host 'FAIL main rating TMDB first'; $fail++ }
if (@(Get-MainRatingSql 'myvideos131' 'scraper').Count) { Write-Host 'FAIL main rating scraper changed something'; $fail++ }
try { Save-MainRating 'average' | Out-Null; Write-Host 'FAIL Save-MainRating accepted an unknown choice'; $fail++ } catch { }
# The refresh refuses a rating table it does not recognise (the fake database answers 'x' to SHOW COLUMNS).
try { Update-Ratings 'test' | Out-Null; Write-Host 'FAIL Update-Ratings ran on an unknown rating table'; $fail++ }
catch { if ($_.Exception.Message -notmatch 'Unexpected Kodi rating table') { Write-Host "FAIL Update-Ratings: $($_.Exception.Message)"; $fail++ } }
if (-not (Get-Data '/api/ping' $Req).ok) { Write-Host 'FAIL /api/ping'; $fail++ }
$keepRoot = $script:KslRoot; $script:KslRoot = $tmp
Write-DashLog 'stopped: test'
if (-not (Select-String -Path (Join-Path $tmp 'dashboard.log') -Pattern 'PC  stopped: test' -Quiet)) { Write-Host 'FAIL Write-DashLog'; $fail++ }
$script:KslRoot = $keepRoot
Write-Host 'checked library media'
# ---------------------------------------------------------------- title details
# Rows and Q give the whole list as ONE object: piped, or inside @(), several rows became one (a cast of one person with
# every name, ratings without a value). No script may read them that way.
foreach ($file in Get-ChildItem (Join-Path $repo 'pc\*.ps1')) {
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
    foreach ($c in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and @('Rows', 'Q', 'Invoke-MariaQuery') -contains $n.GetCommandName() }, $true)) {
        $line = $c.Parent
        $piped = $line.PipelineElements.Count -gt 1 -and $line.PipelineElements[1].Extent.Text -ne 'Out-Null'
        if ($piped -or $line.Parent.Parent -is [System.Management.Automation.Language.ArrayExpressionAst]) { Write-Host "FAIL $($file.Name):$($c.Extent.StartLineNumber) reads the rows as one object"; $fail++ }
    }
}
& {
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos131')) }
        if ($Sql -match 'FROM \w+\.rating ') { return ,@(@('1', 'imdb', '6.14', '1200'), @('2', 'themoviedb', '5.9', '50')) }
        if ($Sql -match 'actor_link') { return ,@(@('Ann', 'A', ''), @('Bob', 'B', 'https://image.tmdb.org/t/p/original/b.jpg')) }
        if ($Sql -match 'FROM \w+\.uniqueid ') { return ,@(@('imdb', 'tt1'), @('tmdb', '77')) }
        if ($Sql -match 'episode_view') { return ,@(@('1', '8', '8'), @('2', '6', '0')) }
        if ($Sql -match 'FROM \w+\.movie_view') { return ,@(,@('One', '', '', '2020', '60', '', '', '', '0', '', '', '0', '0', '', '', '1', '')) }
        if ($Sql -match 'FROM \w+\.tvshow_view') { return ,@(,@('Show', '', '2020', '', '', '14', '8', '2', '', '', '', '1', '')) }
        return ,@()
    }
    foreach ($kind in 'movie', 'tvshow') {
        $t = Get-TitleDetail $kind 5
        $got = "$(($t.ratings | ForEach-Object { "$($_.source) $(Format-Num $_.rating) $($_.votes) $($_.default)" }) -join ';')|$(($t.cast | ForEach-Object { "$($_.name) $($_.role) $($_.thumb)" }) -join ';')|$(($t.ids | ForEach-Object { "$($_.type) $($_.value)" }) -join ';')"
        if ($got -ne 'IMDb 6.1 1200 True;TMDB 5.9 50 False|Ann A ;Bob B https://image.tmdb.org/t/p/w185/b.jpg|imdb tt1;tmdb 77') { Write-Host "FAIL details of a $kind with two of each: $got"; $script:fail++ }
    }
    if ((($t.seasons | ForEach-Object { "$($_.season):$($_.watched)/$($_.episodes)" }) -join ';') -ne '1:8/8;2:0/6') { Write-Host "FAIL seasons: $($t.seasons | ConvertTo-Json -Compress)"; $script:fail++ }
}
Write-Host 'checked title details'
# ---------------------------------------------------------------- trailers
foreach ($t in @(@('plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI', 'm08TxIsFTRI'), @('plugin://plugin.video.youtube/?action=play_video&videoid=KzZf7EJ3W9s', 'KzZf7EJ3W9s'),
                 @('https://www.youtube.com/watch?v=mHC6FzMhBeI', 'mHC6FzMhBeI'), @('https://youtu.be/x1yfGmXWvS8', 'x1yfGmXWvS8'), @('', $null), @('/movies/trailer.mkv', $null))) {
    if ((Get-YouTubeKey $t[0]) -ne $t[1]) { Write-Host "FAIL Get-YouTubeKey $($t[0])"; $fail++ }
}
if ((Format-TrailerPath 'm08TxIsFTRI' 'plugin://plugin.video.youtube/?action=play_video&videoid=abcdefghijk') -ne 'plugin://plugin.video.youtube/?action=play_video&videoid=m08TxIsFTRI') { Write-Host 'FAIL Format-TrailerPath old style'; $fail++ }
if ((Format-TrailerPath 'm08TxIsFTRI' '') -ne 'plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI') { Write-Host 'FAIL Format-TrailerPath default'; $fail++ }
$vids = @(@('aaaaaaaaaaa', 'Teaser', 'en', $true, 1080, '2025-01-01'), @('bbbbbbbbbbb', 'Trailer', 'pt', $true, 1080, '2025-01-01'), @('ccccccccccc', 'Trailer', 'en', $false, 2160, '2025-01-01'),
          @('ddddddddddd', 'Trailer', 'en', $true, 1080, '2025-01-01'), @('eeeeeeeeeee', 'Trailer', 'en', $true, 2160, '2024-01-01'), @('bad', 'Trailer', 'en', $true, 1080, '2025-01-01'),
          @('fffffffffff', 'Behind the Scenes', 'en', $true, 1080, '2025-01-01')) |
        ForEach-Object { [pscustomobject]@{ site = 'YouTube'; key = $_[0]; type = $_[1]; iso_639_1 = $_[2]; official = $_[3]; size = $_[4]; published_at = $_[5]; name = $_[0] } }
$vids += [pscustomobject]@{ site = 'Vimeo'; key = 'ggggggggggg'; type = 'Trailer'; iso_639_1 = 'en'; official = $true; size = 1080; published_at = '2025-01-01'; name = 'v' }
$order = (@(Select-TrailerOptions $vids 'aaaaaaaaaaa') | ForEach-Object key) -join ','
if ($order -ne 'aaaaaaaaaaa,eeeeeeeeeee,ddddddddddd,bbbbbbbbbbb,ccccccccccc') { Write-Host "FAIL trailer order: $order"; $fail++ }
$one = ConvertTo-Json -InputObject @(Select-TrailerOptions @($vids[3]) '') -Compress
if ($one -notmatch '^\[') { Write-Host 'FAIL one trailer is not a list'; $fail++ }
# .nfo: the <trailer> of a Kodi movie .nfo is set; other files are left alone.
$nfoDir = "$tmp\MEDIA\MOVIES\One (2020)"
[IO.File]::WriteAllText("$nfoDir\One (2020).nfo", "<?xml version=`"1.0`" encoding=`"utf-8`"?>`n<movie>`n  <title>One</title>`n  <trailer>plugin://old</trailer>`n</movie>")
[IO.File]::WriteAllText("$nfoDir\movie.nfo", 'https://www.themoviedb.org/movie/1')
$n = Set-NfoTrailer "$nfoDir\One (2020).mkv" 'plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI'
$x = [xml](Get-Content -LiteralPath "$nfoDir\One (2020).nfo" -Raw)
if ($n -ne 1 -or $x.movie.trailer -ne 'plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI' -or $x.movie.title -ne 'One') { Write-Host "FAIL Set-NfoTrailer ($n): $($x.movie.trailer)"; $fail++ }
if ((Get-Content -LiteralPath "$nfoDir\movie.nfo" -Raw).Trim() -ne 'https://www.themoviedb.org/movie/1') { Write-Host 'FAIL Set-NfoTrailer changed a URL-only .nfo'; $fail++ }
foreach ($bad in @(@(5, 'short'), @(5, "abc'; DROP x"), @(0, 'm08TxIsFTRI'))) {
    foreach ($kind in 'movie', 'tvshow') {
        try { Set-TitleTrailer $kind $bad[0] $bad[1] | Out-Null; Write-Host "FAIL Set-TitleTrailer accepted $kind $($bad[0]) $($bad[1])"; $fail++ } catch { }
    }
}
try { Set-TitleTrailer 'episode' 5 'm08TxIsFTRI' | Out-Null; Write-Host 'FAIL Set-TitleTrailer accepted an episode'; $fail++ } catch { }
if ((Restore-ChosenTrailers) -ne 0) { Write-Host 'FAIL Restore-ChosenTrailers with no choices'; $fail++ }
if ((Restore-ChosenTrailers 'tvshow') -ne 0) { Write-Host 'FAIL Restore-ChosenTrailers with no TV show choices'; $fail++ }
# TV shows: one trailer per show, in tvshow.c16, with their own table of choices.
& {
    $dir = "$tmp\MEDIA\SERIES\Trailer Show"; $nfo = "$dir\tvshow.nfo"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $new = 'plugin://plugin.video.youtube/play/?video_id=m08TxIsFTRI'
    $script:tr = @{ sql = @(); db = 'myvideos131'; trailer = ''; own = $false; asked = @() }
    function Get-DashConfig { [pscustomobject]@{ shares = @("$tmp\MEDIA"); tmdb = [pscustomobject]@{ key = ('a' * 32) } } }
    function Add-Activity { }
    function Get-YouTubeCountry { $null }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:tr.sql += $Sql
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@($script:tr.db)) }
        if ($Sql -match '^SHOW TABLES') { return ,@(,@('x')) }
        if ($Sql -match 'FROM kodi_shared\.show_trailer_choice') { return ,@(,@('1416', 'm08TxIsFTRI')) }
        if ($Sql -match 'FROM kodi_shared\.trailer_choice') { return ,@() }
        if ($Sql -match 'ROW_COUNT') { return ,@(,@('1')) }
        if ($Sql -match "^SELECT type, value FROM \w+\.uniqueid WHERE media_type = 'tvshow'") { return ,@(@('tmdb', '1416'), @('imdb', 'tt0413573')) }
        if ($Sql -match '^SELECT c00, IFNULL\(LEFT\(c05') { return ,@(,@('Trailer Show', '2005', $script:tr.trailer, 'nfs://pc/x/MEDIA/SERIES/Trailer Show/', '')) }
        if ($Sql -match "^SELECT IFNULL\(v\.c16") { return ,@(,@($new, 'nfs://pc/x/MEDIA/SERIES/Trailer Show/', '')) }
        if ($Sql -match "^SELECT IFNULL\(c16, ''\) FROM \w+\.tvshow ") { return ,@(,@($script:tr.trailer)) }
        return ,@()
    }
    function Invoke-RestMethod { param($Uri, $Headers, $TimeoutSec)
        $script:tr.asked += $Uri
        $v = [pscustomobject]@{ site = 'YouTube'; key = 'm08TxIsFTRI'; type = 'Trailer'; iso_639_1 = 'en'; official = $true; size = 1080; published_at = '2025-01-01'; name = 'Official' }
        if ($Uri -match '/season/2/videos') { return [pscustomobject]@{ results = @($v) } }
        if ($Uri -match '/tv/1416/videos') { return [pscustomobject]@{ results = @($(if ($script:tr.own) { $v })) } }
        if ($Uri -match '/tv/1416\?') { return [pscustomobject]@{ seasons = @(0, 1, 2 | ForEach-Object { [pscustomobject]@{ season_number = $_ } }) } }
        return [pscustomobject]@{ results = @() }
    }
    $o = Get-TrailerOptions 'tvshow' 7
    if (@($o.options).Count -ne 1 -or $o.options[0].name -ne 'Season 2: Official' -or ($script:tr.asked -match '/season/0/')) { Write-Host "FAIL show trailers from its seasons: $($o | ConvertTo-Json -Compress -Depth 4)"; $script:fail++ }
    $script:tr.own = $true; $script:tr.asked = @()
    $o = Get-TrailerOptions 'tvshow' 7
    if (@($o.options).Count -ne 1 -or $o.options[0].name -ne 'Official' -or ($script:tr.asked -match '/season/')) { Write-Host "FAIL the show's own trailers: $($o | ConvertTo-Json -Compress -Depth 4)"; $script:fail++ }

    # The .nfo made by Fix match (only an address) stays as it is; one with the show's data gets the trailer.
    $url = 'https://www.themoviedb.org/tv/1416/episode_group/6a7364220da84991ce9c8198'
    [IO.File]::WriteAllText($nfo, $url)
    $script:tr.sql = @()
    $msg = Set-TitleTrailer 'tvshow' 7 'm08TxIsFTRI'
    $sql = $script:tr.sql -join "`n"
    if ($sql -notmatch [regex]::Escape("UPDATE myvideos131.tvshow SET c16 = '$new' WHERE idShow = 7") -or $sql -notmatch "INTO kodi_shared\.show_trailer_choice .*'1416', 'm08TxIsFTRI'" -or
        $sql -match 'INTO kodi_shared\.trailer_choice') { Write-Host "FAIL Set-TitleTrailer tvshow: $sql"; $script:fail++ }
    if ([IO.File]::ReadAllText($nfo) -ne $url -or $msg -match 'nfo') { Write-Host "FAIL the Fix match .nfo was changed: $msg"; $script:fail++ }
    [IO.File]::WriteAllText($nfo, "<?xml version=`"1.0`" encoding=`"utf-8`"?>`n<tvshow>`n  <title>Trailer Show</title>`n</tvshow>")
    if ((Restore-ChosenTrailers 'tvshow') -ne 1) { Write-Host 'FAIL Restore-ChosenTrailers tvshow count'; $script:fail++ }
    $x = [xml][IO.File]::ReadAllText($nfo)
    if ($x.tvshow.trailer -ne $new -or $x.tvshow.title -ne 'Trailer Show') { Write-Host "FAIL tvshow.nfo trailer: $($x.OuterXml)"; $script:fail++ }
    if ((Restore-ChosenTrailers 'movie') -ne 0) { Write-Host 'FAIL a TV show choice was applied to movies'; $script:fail++ }
    # A Kodi library this was not written for: nothing is changed.
    $script:tr.db = 'myvideos140'; $script:tr.sql = @()
    try { Set-TitleTrailer 'tvshow' 7 'm08TxIsFTRI' | Out-Null; Write-Host 'FAIL Set-TitleTrailer on an unknown library'; $script:fail++ } catch { }
    if ((Restore-ChosenTrailers 'tvshow') -ne 0 -or ($script:tr.sql -match '^(UPDATE|INSERT)')) { Write-Host 'FAIL trailers written to an unknown library'; $script:fail++ }
}
# Trailers that do not play in this country: the scraper's are replaced, the user's are not.
& {
    $script:TrailerCheckFile = Join-Path $tmp 'youtube-countries.json'
    $script:bl = @{ sql = @(); acts = @(); by = ''; choice = ''; trailer = 'aaaaaaaaaaa'; country = 'PT'; asked = @(); videos = @('aaaaaaaaaaa', 'bbbbbbbbbbb', 'ccccccccccc') }
    $plays = @{ aaaaaaaaaaa = @('US', 'CA'); bbbbbbbbbbb = @('US'); ccccccccccc = @('PT', 'US'); ddddddddddd = @() }
    function Get-DashConfig { [pscustomobject]@{ shares = @("$tmp\MEDIA"); tmdb = [pscustomobject]@{ key = ('a' * 32) } } }
    function Add-Activity([string]$B, [string]$C, [string]$Kind, [string]$Item, [string]$Detail) { $script:bl.acts += "$Item | $Detail" }
    function Get-YouTubeCountry { $script:YouTubeCountry = $script:bl.country; return $script:bl.country }
    function Get-YouTubeCountries([string[]]$Keys) { $f = @{}; foreach ($x in $Keys) { $script:bl.asked += $x; if ($plays.ContainsKey($x)) { $f[$x] = $plays[$x] } }; return $f }
    function Invoke-Tmdb([string]$Path) {
        return [pscustomobject]@{ results = @($script:bl.videos | ForEach-Object { [pscustomobject]@{ site = 'YouTube'; key = $_; type = 'Trailer'; iso_639_1 = 'en'; official = $true; size = 1080; published_at = '2025-01-01'; name = $_ } }) }
    }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:bl.sql += $Sql
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos131')) }
        if ($Sql -match '^SHOW TABLES') { return ,@(,@('x')) }
        if ($Sql -match '^SELECT chosen_by') { if ($script:bl.by) { return ,@(,@($script:bl.by)) }; return ,@() }
        if ($Sql -match '^SELECT (idMovie|idShow), (c19|c16) FROM') { return ,@(@('5', "plugin://plugin.video.youtube/play/?video_id=$($script:bl.trailer)"), @('6', 'plugin://plugin.video.youtube/play/?video_id=ccccccccccc')) }
        if ($Sql -match '^SELECT type, value FROM') { return ,@(,@('tmdb', '77')) }
        if ($Sql -match '^SELECT c00, ') { return ,@(,@('One', '2020', "plugin://plugin.video.youtube/play/?video_id=$($script:bl.trailer)", 'nfs://pc/x/MEDIA/MOVIES/None/', 'None.mkv')) }
        return ,@()
    }
    function Reset-Blocked { $script:bl.sql = @(); $script:bl.acts = @(); $script:bl.asked = @(); Remove-Item -LiteralPath $script:TrailerCheckFile -ErrorAction SilentlyContinue }
    function Get-Writes { return (@($script:bl.sql | Where-Object { $_ -match '^(UPDATE|INSERT|DELETE)' }) -join "`n") }
    foreach ($case in @(@('movie', 'movie SET c19', 'trailer_choice'), @('tvshow', 'tvshow SET c16', 'show_trailer_choice'))) {
        Reset-Blocked
        $n = Update-BlockedTrailers $case[0]; $w = Get-Writes
        if ($n -ne 1 -or $w -notmatch "$($case[1]) = '[^']*ccccccccccc' WHERE" -or $w -notmatch "kodi_shared\.$($case[2]) .*'77', 'ccccccccccc', 'PC agent \(automatic\)'") { Write-Host "FAIL blocked $($case[0]) trailer not replaced ($n): $w"; $script:fail++ }
        if ("$($script:bl.acts)" -ne 'Trailer replaced: One (2020) | the other one is not available in Portugal') { Write-Host "FAIL history of the replaced trailer: $($script:bl.acts)"; $script:fail++ }
    }
    # One replaced by the agent before may be replaced again; the user's never.
    Reset-Blocked; $script:bl.by = 'PC agent (automatic)'
    if ((Update-BlockedTrailers 'movie') -ne 1) { Write-Host 'FAIL an automatic trailer that got blocked was kept'; $script:fail++ }
    foreach ($by in 'KODI SALA', 'PC dashboard') {
        Reset-Blocked; $script:bl.by = $by
        if ((Update-BlockedTrailers 'movie') -ne 0 -or (Get-Writes)) { Write-Host "FAIL the trailer chosen by $by was replaced"; $script:fail++ }
    }
    $script:bl.by = ''
    # Nothing that plays here: kept, and not looked for again the same day.
    Reset-Blocked; $script:bl.videos = @('aaaaaaaaaaa', 'bbbbbbbbbbb', 'ddddddddddd')
    if ((Update-BlockedTrailers 'movie') -ne 0 -or (Get-Writes)) { Write-Host 'FAIL replaced by a trailer not known to play'; $script:fail++ }
    $script:bl.asked = @()
    if ((Update-BlockedTrailers 'movie') -ne 0 -or $script:bl.asked.Count) { Write-Host "FAIL asked YouTube again the same day: $($script:bl.asked)"; $script:fail++ }
    # Plays here, not known, no answer from YouTube, or no country: nothing changes.
    $script:bl.videos = @('ccccccccccc')
    foreach ($t in 'ccccccccccc', 'ddddddddddd', 'eeeeeeeeeee') {
        Reset-Blocked; $script:bl.trailer = $t
        if ((Update-BlockedTrailers 'movie') -ne 0 -or (Get-Writes)) { Write-Host "FAIL trailer $t was replaced"; $script:fail++ }
    }
    Reset-Blocked; $script:bl.trailer = 'aaaaaaaaaaa'; $script:bl.country = $null
    if ((Update-BlockedTrailers 'movie') -ne 0 -or (Get-Writes)) { Write-Host 'FAIL replaced without knowing the country'; $script:fail++ }
    # The list: blocked ones last, marked; one video is still a list.
    $script:bl.country = 'PT'
    $list = @(Set-BlockedOptions @('aaaaaaaaaaa', 'ddddddddddd', 'ccccccccccc' | ForEach-Object { [pscustomobject]@{ key = $_ } }))
    if (($list | ForEach-Object { "$($_.key[0])$([int]$_.blocked)" }) -join ',' -ne 'd0,c0,a1') { Write-Host "FAIL blocked trailers in the list: $($list | ConvertTo-Json -Compress)"; $script:fail++ }
    # Searching YouTube: several titles; the ones with the title in their name first, no reviews of half an hour.
    function New-Video([string]$Key, [string]$Name, [string]$Length) {
        [pscustomobject]@{ videoRenderer = [pscustomobject]@{ videoId = $Key; title = [pscustomobject]@{ runs = @([pscustomobject]@{ text = $Name }) }; ownerText = [pscustomobject]@{ runs = @([pscustomobject]@{ text = 'IGN' }) }
            lengthText = [pscustomobject]@{ simpleText = $Length }; publishedTimeText = [pscustomobject]@{ simpleText = '3 months ago' } } }
    }
    function New-Answer($Videos) { [pscustomobject]@{ contents = [pscustomobject]@{ twoColumnSearchResultsRenderer = [pscustomobject]@{ primaryContents = [pscustomobject]@{ sectionListRenderer = [pscustomobject]@{
        contents = @([pscustomobject]@{ itemSectionRenderer = [pscustomobject]@{ contents = @([pscustomobject]@{ adSlotRenderer = 1 }) + @($Videos) } }, [pscustomobject]@{ continuationItemRenderer = 1 }) } } } } } }
    $amelie = "Am$([char]0xE9)lie"
    foreach ($case in @(@('The Cycle', @((New-Video 'aaaaaaaaaaa' 'The Circle | Official Trailer' '0:41'), (New-Video 'bbbbbbbbbbb' 'THE CYCLE review' '26:10'), (New-Video 'ccccccccccc' 'THE CYCLE Official Trailer (2026)' '2:31')), 'ca'),
                        @('It', @((New-Video 'ddddddddddd' 'Wait for it' '1:00'), (New-Video 'eeeeeeeeeee' 'Italy by train' '2:00'), (New-Video 'fffffffffff' 'IT - Official Trailer 1' '2:24')), 'dfe'),
                        @($amelie, @((New-Video 'ggggggggggg' 'Another film' '1:00'), (New-Video 'hhhhhhhhhhh' 'AMELIE | Official Trailer' '1:11')), 'hg'), @('Nothing', @(), ''))) {
        $got = (@(Select-SearchOptions (New-Answer $case[1]) $case[0] '') | ForEach-Object { $_.key[0] }) -join ''
        if ($got -ne $case[2]) { Write-Host "FAIL YouTube search for $($case[0]): $got"; $script:fail++ }
    }
    function Invoke-YouTubeSearch([string]$Query) { $script:bl.query = $Query; if ($script:bl.down) { throw 'no network' }; New-Answer @((New-Video 'aaaaaaaaaaa' 'One trailer' '1:00'), (New-Video 'ccccccccccc' 'One | Trailer' '2:00')) }
    foreach ($kind in 'movie', 'tvshow') {
        $r = Find-YouTubeTrailers $kind 5
        $got = ($r.options | ForEach-Object { "$($_.key[0])$([int]$_.blocked)$([int]$_.current) $($_.channel) $($_.length)" }) -join ';'
        if ($script:bl.query -ne 'One (2020) trailer' -or $got -ne 'c00 IGN 2:00;a11 IGN 1:00' -or $r.country -ne 'Portugal') { Write-Host "FAIL Find-YouTubeTrailers ${kind}: $($script:bl.query) -> $got"; $script:fail++ }
    }
    $script:bl.down = $true
    try { Find-YouTubeTrailers 'movie' 5 | Out-Null; Write-Host 'FAIL a failed YouTube search was not reported'; $script:fail++ } catch { if ("$_" -notmatch 'did not answer') { Write-Host "FAIL search error: $_"; $script:fail++ } }
    if (@(Set-BlockedOptions @()).Count -ne 0) { Write-Host 'FAIL empty trailer list'; $script:fail++ }
}
Write-Host 'checked trailers'
# ---------------------------------------------------------------- fix match (TV shows)
foreach ($t in @(@('Show - S01E09 - Title', 'S01E09'), @('show.s1e2.1080p', 'S01E02'), @('Show S01E01E02', 'S01E01,S01E02'), @('Show S01E01-E02 x', 'S01E01,S01E02'), @('Show 1x03', 'S01E03'),
                 @('Show S01E05-1080p', 'S01E05'), @('Show 1920x1080', ''), @('Behind the scenes', ''))) {
    $got = @((Get-EpisodeNumbers $t[0]) | ForEach-Object { Format-Episode $_.season $_.episode }) -join ','
    if ($got -ne $t[1]) { Write-Host "FAIL Get-EpisodeNumbers '$($t[0])' -> '$got'"; $fail++ }
}
& {
    $dir = "$tmp\MEDIA\SERIES\Solitude (2024)"
    New-Item -ItemType Directory -Force -Path "$dir\Season 01" | Out-Null
    1..16 | ForEach-Object { 'x' | Set-Content ("$dir\Season 01\Solitude - S01E{0:00}.mkv" -f $_) }
    'x' | Set-Content "$dir\Season 01\Solitude - S01E01.nfo"
    $good = '6a7364220da84991ce9c8198'
    $script:mt = @{ sql = @(); episodes = '8'; folders = '1'; scraper = 'metadata.tvshows.themoviedb.org.python'; path = 'nfs://pc/x/MEDIA/SERIES/Solitude (2024)/'; status = ''; newId = '5'; allowed = '0' }
    function Get-DashConfig { [pscustomobject]@{ shares = @("$tmp\MEDIA"); tmdb = [pscustomobject]@{ key = ('a' * 32) } } }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:mt.sql += $Sql
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos131')) }
        if ($Sql -match '^SHOW TABLES') { return ,@(,@('match_requests')) }
        if ($Sql -match "^SELECT IFNULL\(v\.c00") { return ,@(,@('Solitude', $script:mt.path, $script:mt.episodes, $script:mt.folders, '207333', $script:mt.scraper)) }
        if ($Sql -match 'guard_config') { return ,@(,@('200', $script:mt.allowed)) }
        if ($Sql -match '^SELECT id, CASE status') { if ($script:mt.status) { return ,@(,@('4', $script:mt.status, '', 'KODI SALA', '', '1', '207333', '')) }; return ,@() }
        if ($Sql -match '^SELECT HEX') { return ,@(,@("$($script:mt.renames)")) }
        if ($Sql -match 'f\.playCount') { return ,$script:mt.watched }
        if ($Sql -match 'np_updated') { return ,@(,@('KODI SALA', "$($script:mt.playing)")) }
        if ($Sql -match "task = 'scan'") { return ,@(,@($script:mt.scan)) }
        if ($Sql -match '^SELECT strPath, strFileName FROM') { return ,@(2..7 | ForEach-Object { ,@('nfs://pc/x/MEDIA/SERIES/Two Ways/Season 01/', ('Solitude - S02E{0:00}.mkv' -f $_)) }) }
        if ($Sql -match '^SELECT v\.idShow') { return ,@(,@('7', 'Solitude', $script:mt.path)) }
        if ($Sql -match 'FROM kodi_shared\.clients') { return ,@(@('KODI SALA', $script:MatchAddon, '1'), @('KODI PAIS', '1.5.20', '1'), @('OFF', '9.0.0', '0')) }
        if ($Sql -match 'INSERT INTO kodi_shared\.match_requests') { if ($script:mt.newId) { return ,@(,@($script:mt.newId)) }; return ,@() }
        return ,@()
    }
    function Invoke-Tmdb([string]$Path) {
        switch -Regex ($Path) {
            '^/tv/207333/episode_groups$' { return [pscustomobject]@{ results = @([pscustomobject]@{ id = '6a7364220da84991ce9c8198'; name = 'Absolute' }) } }
            '^/tv/episode_group/' { return [pscustomobject]@{ groups = @([pscustomobject]@{ order = 1; episodes = @(0..15 | ForEach-Object { [pscustomobject]@{ order = $_; name = "Chapter $($_ + 1)"; id = 1000 + $_ + 1 } }) }) } }
            '^/tv/207333(\?append_to_response=season/1,season/2)?$' {
                return [pscustomobject]@{ id = 207333; name = 'Solitude'; original_name = 'Soledad'; first_air_date = '2024-12-11'; number_of_seasons = 2; number_of_episodes = 16; poster_path = '/p.jpg'; seasons = @([pscustomobject]@{ season_number = 1 }, [pscustomobject]@{ season_number = 2 })
                    'season/1' = [pscustomobject]@{ episodes = @(1..8 | ForEach-Object { [pscustomobject]@{ season_number = 1; episode_number = $_; name = "Chapter $_"; id = 1000 + $_ } }) }
                    'season/2' = [pscustomobject]@{ episodes = @(9..16 | ForEach-Object { [pscustomobject]@{ season_number = 2; episode_number = $_ - 8; name = "Chapter $_"; id = 1000 + $_ } }) } } }
            '^/search/tv\?query=Solitude&first_air_date_year=2024$' { return [pscustomobject]@{ results = @([pscustomobject]@{ id = 207333; name = 'Solitude'; original_name = 'Solitude'; first_air_date = '' }) } }
            default { throw "unexpected TMDB call $Path" }
        }
    }
    function Bad([string]$What, [scriptblock]$Do, [string]$Expect) {
        try { & $Do | Out-Null; Write-Host "FAIL fix match accepted $What"; $script:fail++ }
        catch { if ($_.Exception.Message -notmatch $Expect) { Write-Host "FAIL fix match, ${What}: $($_.Exception.Message)"; $script:fail++ } }
    }
    $Req.QueryString = @{ id = '7'; tmdb = '207333'; q = 'Solitude (2024)' }
    $i = ConvertTo-Json -InputObject (Get-Data '/api/match' $Req) -Depth 6 | ConvertFrom-Json
    Assert-List $i 'notes' 'match'; Assert-List $i 'tvs.on' 'match'
    if ($i.files -ne 16 -or $i.tmdb -ne '207333' -or $i.too_big -or @($i.tvs.on).Count -ne 1 -or $i.tvs.on[0] -ne 'KODI SALA' -or "$($i.notes)" -notmatch '1 episode file') { Write-Host "FAIL match info: $(ConvertTo-Json $i -Compress)"; $script:fail++ }
    $raw = ConvertTo-Json -InputObject (Get-Data '/api/match/search' $Req) -Depth 5 -Compress
    if ($raw -notmatch '^\[.*207333') { Write-Host "FAIL match search: $raw"; $script:fail++ }
    $o = Get-Data '/api/match/orders' $Req
    if ($o.orders.Count -ne 2 -or $o.orders[0].group -ne $good -or $o.orders[0].matched -ne 16 -or $o.orders[1].matched -ne 8 -or $o.orders[0].rows[8].title -ne 'Chapter 9' -or $o.orders[1].rows[8].ok) {
        Write-Host "FAIL episode orders: $(ConvertTo-Json $o -Depth 3 -Compress)"; $script:fail++ }

    # refusals leave no file behind
    Bad 'a bad group' { Set-ShowMatch 7 '207333' "x' OR 1" } 'Unknown episode order'
    Bad 'a group of another series' { Set-ShowMatch 7 '207333' ('b' * 24) } 'not of this series'
    $script:mt.episodes = '300'; Bad 'a show above the safeguard' { Set-ShowMatch 7 '207333' $good } 'safeguard'
    $script:mt.allowed = '1'; if (Test-MatchTooBig 300) { Write-Host 'FAIL mass removal allowed but still too big'; $script:fail++ }; $script:mt.allowed = '0'; $script:mt.episodes = '8'
    $script:mt.folders = '2'; Bad 'two folders' { Set-ShowMatch 7 '207333' $good } '2 folders'; $script:mt.folders = '1'
    $script:mt.scraper = 'metadata.tvshows.thetvdb.com'; Bad 'another scraper' { Set-ShowMatch 7 '207333' $good } 'only works with'; $script:mt.scraper = ''
    $script:mt.status = 'running'; Bad 'a show being fixed' { Set-ShowMatch 7 '207333' $good } 'still working'; $script:mt.status = ''
    foreach ($p in 'nfs://pc/x/MEDIA/', 'nfs://pc/x/MEDIA/../', 'nfs://pc/x/OTHER/Show/') { $script:mt.path = $p; Bad "the folder $p" { Set-ShowMatch 7 '207333' $good } 'was not found on this PC' }
    $script:mt.path = 'nfs://pc/x/MEDIA/SERIES/Solitude (2024)/'
    $script:mt.newId = ''; Bad 'a request that was not saved' { Set-ShowMatch 7 '207333' $good } 'could not be saved'; $script:mt.newId = '5'
    if (Test-Path -LiteralPath "$dir\tvshow.nfo") { Write-Host 'FAIL a refused fix left a tvshow.nfo'; $script:fail++ }

    # another program's tvshow.nfo is kept once, and comes back when the request fails
    [IO.File]::WriteAllText("$dir\tvshow.nfo", '<tvshow><title>Old</title></tvshow>')
    $script:mt.newId = ''; Bad 'a request that was not saved' { Set-ShowMatch 7 '207333' $good } 'could not be saved'; $script:mt.newId = '5'
    if ([IO.File]::ReadAllText("$dir\tvshow.nfo") -notmatch 'Old') { Write-Host 'FAIL the old tvshow.nfo did not come back'; $script:fail++ }
    $script:mt.sql = @()
    $r = Set-ShowMatch 7 '207333' $good
    Set-ShowMatch 7 '207333' '' | Out-Null
    $ins = @($script:mt.sql | Where-Object { $_ -match 'INSERT INTO kodi_shared\.match_requests' })
    if ($r.request -ne 5 -or $ins.Count -ne 2 -or $ins[0] -notmatch "'207333', '$good', NOW\(\)" -or $ins[1] -notmatch "'207333', NULL, NOW\(\)" -or $ins[0] -match '"') { Write-Host "FAIL match request: $($ins -join ' / ')"; $script:fail++ }
    if (@($script:mt.sql | Where-Object { $_ -match '(?i)\bDELETE\b|UPDATE myvideos' }).Count) { Write-Host 'FAIL fix match changed Kodi data from the PC'; $script:fail++ }
    if ([IO.File]::ReadAllText("$dir\tvshow.nfo") -cne 'https://www.themoviedb.org/tv/207333' -or [IO.File]::ReadAllText("$dir\tvshow.nfo.before-fix-match") -notmatch 'Old' -or @(Get-ChildItem $dir -Filter '*.tmp').Count) {
        Write-Host 'FAIL tvshow.nfo files after the fix'; $script:fail++ }
    Write-MatchNfo $dir (Get-MatchUrl '207333' $good) | Out-Null
    $n = Read-MatchNfo $dir
    if (-not $n.ours -or $n.group -ne $good -or [IO.File]::ReadAllText("$dir\tvshow.nfo") -cne "https://www.themoviedb.org/tv/207333/episode_group/$good") { Write-Host 'FAIL tvshow.nfo with an episode order'; $script:fail++ }
    $ReadOnlyServer = $true
    foreach ($ep in '/api/match', '/api/match/search', '/api/match/orders', '/api/match/status') { if ((Get-Data $ep $Req) -ne $NotFound) { Write-Host "FAIL $ep must not exist on the phone"; $script:fail++ } }
    $ReadOnlyServer = $false
    # ---- numbers of two conventions in one folder: each file gets its own episode
    foreach ($t in @(@('Show - S01E16 - TBA.mkv', 2, 8, 'Show - S02E08 - TBA.mkv'), @('Show.s1e2.1080p.mkv', 1, 3, 'Show.S01E03.1080p.mkv'), @('Show 1x03 x.mkv', 2, 1, 'Show S02E01 x.mkv'), @('Show the end.mkv', 2, 8, 'Show the end S02E08.mkv'))) {
        $got = Get-EpisodeFileName $t[0] $t[1] $t[2]
        if ($got -cne $t[3]) { Write-Host "FAIL Get-EpisodeFileName $($t[0]) -> $got"; $script:fail++ }
    }
    $two = "$tmp\MEDIA\SERIES\Two Ways"
    New-Item -ItemType Directory -Force -Path "$two\Season 01" | Out-Null
    $sub = "$two\Season 01"; $e16 = "Solitude [x] - S01E16 - TBA"; $e08 = "Solitude [x] - S02E08 - TBA"
    foreach ($n in (2..7 | ForEach-Object { 'Solitude - S02E{0:00}.mkv' -f $_ })) { [IO.File]::WriteAllText("$sub\$n", $n) }
    foreach ($n in '.mkv', '.pt.srt', '.nfo', '-thumb.jpg') { [IO.File]::WriteAllText("$sub\$e16$n", "e16$n") }
    [IO.File]::WriteAllText("$sub\Notes S01E16.txt", 'x')
    $script:mt.path = 'nfs://pc/x/MEDIA/SERIES/Two Ways/'; $script:mt.sql = @(); $script:mt.arr = @(); $script:mt.sonarrDown = $false; $script:mt.playing = ''; $script:mt.renames = ''
    $script:mt.watched = @(,@('nfs://pc/x/MEDIA/SERIES/Two Ways/Season 01/', "$e16.mkv", '1', '2026-12-01 21:00:00'))
    function Get-DashConfig { [pscustomobject]@{ shares = @("$tmp\MEDIA"); tmdb = [pscustomobject]@{ key = ('a' * 32) }; sonarr = [pscustomobject]@{ url = 'http://x'; key = 'k' } } }
    function Invoke-Arr([string]$Service, [string]$Path, [string]$Method = 'GET', $Body = $null, [int]$TimeoutSec = 8) {
        if ($script:mt.sonarrDown) { throw 'no answer' }
        if ($Method -eq 'PUT') { $script:mt.arr += "$($Body.episodeIds -join ',')=$($Body.monitored)"; return }
        switch -Regex ($Path) {
            '/series$' { [pscustomobject]@{ id = 3; path = "$two" }; return }
            '/episodefile\?seriesId=3$' { [pscustomobject]@{ id = 50; path = "$sub\$e16.mkv" }; [pscustomobject]@{ id = 51; path = "$sub\Solitude - S02E02.mkv" }; return }
            '/episode\?seriesId=3$' { [pscustomobject]@{ id = 900; monitored = $true; episodeFileId = 50 }; [pscustomobject]@{ id = 901; monitored = $true; episodeFileId = 51 }; return }
        }
    }
    function Sent-Renames { $x = @($script:mt.sql | Where-Object { $_ -match "FROM_BASE64\('([^']+)'\)" })[-1]; if (-not $x) { return $null }
        [void]($x -match "FROM_BASE64\('([^']+)'\)"); $script:mt.renames = ([BitConverter]::ToString([Convert]::FromBase64String($Matches[1])) -replace '-', '')
        return ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json) }
    function Names { return (@(Get-ChildItem -LiteralPath $sub -File | ForEach-Object { $_.Name } | Sort-Object) -join '|') }
    $before = Names
    $o = Get-MatchOrders 7 '207333'
    $own = $o.orders[0]; $r16 = @($own.rows | Where-Object { $_.code -eq 'S01E16' })[0]
    if ($own.group -ne '' -or $own.matched -ne 6 -or $r16.to -ne 'S02E08' -or $r16.to_title -ne 'Chapter 16' -or $r16.why -notmatch 'Absolute' -or @($own.rows | Where-Object { $_.to }).Count -ne 1 -or $own.list.Count -ne 16) { Write-Host "FAIL per-file suggestion: $(ConvertTo-Json $own.rows -Compress)"; $script:fail++ }
    $abs = $o.orders[1]
    if (@($abs.rows | ForEach-Object { "$($_.code)>$($_.to)" }) -join ' ' -notmatch 'S02E02>S01E10' -or @($abs.rows | Where-Object { $_.to }).Count -ne 6) { Write-Host "FAIL suggestions in the absolute order: $(ConvertTo-Json $abs.rows -Compress)"; $script:fail++ }
    # by the title in the name; and never two files for one episode
    $list = @((New-OrderEpisode 1 1 'Episode 1' '1'), (New-OrderEpisode 1 2 "The Queen's Caf$([char]0xE9)" '2'), (New-OrderEpisode 1 3 'It Rained' '3'))
    $fs = @('Show S01E01 The Queens Cafe 1080p.mkv', 'Show S05E09 It.Rained.mkv', 'Show S06E09 It Rained.mkv', 'Show S01E01E02.mkv') | ForEach-Object { [pscustomobject]@{ name = $_; rel = $_; numbers = (Get-EpisodeNumbers $_) } }
    $ord = @(New-MatchOrder '' 'x' 1 3 $list $fs); Add-MatchSuggestions $ord $fs
    $list2 = @((New-OrderEpisode 1 1 'Episode 1' '1'), (New-OrderEpisode 1 2 "The Queen's Caf$([char]0xE9)" '2'), (New-OrderEpisode 1 3 'It Rained' '3'))
    $ord2 = @(New-MatchOrder '' 'x' 1 3 $list2 @($fs[0..1])); Add-MatchSuggestions $ord2 @($fs[0..1])
    if ((@($ord[0].rows | ForEach-Object { $_.to }) -join ',') -ne ',,,' -or (@($ord2[0].rows | ForEach-Object { $_.to }) -join ',') -ne 'S01E02,S01E03') { Write-Host "FAIL suggestions by title: $(@($ord[0].rows | ForEach-Object { $_.to }) -join ',') / $(@($ord2[0].rows | ForEach-Object { $_.to }) -join ',')"; $script:fail++ }

    # refusals and failures change nothing
    $fix = @([pscustomobject]@{ rel = "Season 01\$e16.mkv"; code = 'S02E08' })
    Bad 'a file outside the folder' { Set-ShowMatch 7 '207333' '' @([pscustomobject]@{ rel = '..\x.mkv'; code = 'S02E08' }) } 'files in this folder changed'
    Bad 'a bad number' { Set-ShowMatch 7 '207333' '' @([pscustomobject]@{ rel = $fix[0].rel; code = '..\S02E08' }) } 'Unknown episode number'
    Bad 'an episode another file has' { Set-ShowMatch 7 '207333' '' @([pscustomobject]@{ rel = $fix[0].rel; code = 'S02E07' }) } 'Two files would be S02E07'
    $script:mt.playing = 'Solitude S02E03 - x'; Bad 'a show being played' { Set-ShowMatch 7 '207333' '' $fix } 'is playing this show'; $script:mt.playing = ''
    $script:mt.sonarrDown = $true; Bad 'Sonarr off' { Set-ShowMatch 7 '207333' '' $fix } 'Sonarr did not answer'; $script:mt.sonarrDown = $false
    $script:mt.newId = ''; Bad 'a request that was not saved' { Set-ShowMatch 7 '207333' '' $fix } 'could not be saved'; $script:mt.newId = '5'
    if (($script:mt.arr -join ' ') -ne '900=False 900=True') { Write-Host "FAIL Sonarr was not put back: $($script:mt.arr -join ' ')"; $script:fail++ }
    $lock = [IO.File]::Open("$sub\$e16.pt.srt", 'Open', 'Read', 'None')
    try { Bad 'a file in use' { Set-ShowMatch 7 '207333' '' $fix } 'being played' } finally { $lock.Close() }
    if ((Names) -cne $before -or (Test-Path -LiteralPath "$two\tvshow.nfo") -or -not ($script:mt.sql | Where-Object { $_ -match "SET status = 'failed', renames = NULL" })) { Write-Host "FAIL a refused rename left something: $(Names)"; $script:fail++ }

    # the fix: video, subtitles, .nfo and picture; the TV learns the names and what was watched
    $script:mt.sql = @(); $script:mt.arr = @()
    Set-ShowMatch 7 '207333' '' $fix | Out-Null
    $s = Sent-Renames; $v = @($s.files | Where-Object { $_.video })
    if ((Names) -cne ($before -replace [regex]::Escape($e16), $e08 -split '\|' | Sort-Object | ForEach-Object -Begin { $a = @() } -Process { $a += $_ } -End { $a -join '|' })) { Write-Host "FAIL names after the fix: $(Names)"; $script:fail++ }
    if ($v.Count -ne 1 -or $v[0].dir -ne 'Season 01/' -or $v[0].old -cne "$e16.mkv" -or $v[0].new -cne "$e08.mkv" -or $v[0].plays -ne 1 -or $v[0].last -ne '2026-12-01 21:00:00' -or @($s.files).Count -ne 4 -or "$($s.sonarr)" -ne '900' -or ($script:mt.arr -join ' ') -ne '900=False') { Write-Host "FAIL what the TV gets: $(ConvertTo-Json $s -Compress -Depth 4)"; $script:fail++ }
    $order = @($script:mt.sql | Where-Object { $_ -match "^INSERT.*'preparing'|SET status = 'waiting'" })
    if ($order.Count -ne 2 -or $order[0] -notmatch 'INSERT' -or ($order -join '') -match '"') { Write-Host "FAIL rename request: $($order -join ' / ')"; $script:fail++ }
    if (@($script:mt.sql | Where-Object { $_ -match '(?i)\bDELETE\b|UPDATE myvideos' }).Count) { Write-Host 'FAIL the per-file fix changed Kodi data from the PC'; $script:fail++ }

    # a second change before a TV ran the first one keeps the first name Kodi knows, and what was watched
    $script:mt.status = 'pending'; $script:mt.sql = @(); $script:mt.watched = @()
    Set-ShowMatch 7 '207333' '' @([pscustomobject]@{ rel = "Season 01\$e08.mkv"; code = 'S02E09' }) | Out-Null
    $s = Sent-Renames; $v = @($s.files | Where-Object { $_.video })
    if ($v.Count -ne 1 -or $v[0].old -cne "$e16.mkv" -or $v[0].new -notmatch 'S02E09' -or $v[0].plays -ne 1) { Write-Host "FAIL two changes in a row: $(ConvertTo-Json $s -Compress -Depth 4)"; $script:fail++ }
    # undo, after a TV finished
    $script:mt.status = 'done'; $script:mt.sql = @(); $script:mt.arr = @()
    $i = Get-MatchInfo 7
    if ($i.renamed -ne 1 -or -not $i.sonarr) { Write-Host "FAIL undo is not offered: $($i.renamed)"; $script:fail++ }
    Undo-ShowMatch 7 | Out-Null
    $s = Sent-Renames
    if ((Names) -cne $before -or -not $s.undo -or ($script:mt.arr -join ' ') -ne '900=True') { Write-Host "FAIL undo: $(Names) $($script:mt.arr -join ' ')"; $script:fail++ }
    if ((Get-MatchInfo 7).renamed -ne 0) { Write-Host 'FAIL undo offered again'; $script:fail++ }
    Bad 'a second undo' { Undo-ShowMatch 7 } 'no names to put back'
    # two files that swap numbers
    $script:mt.status = ''; $script:mt.renames = ''
    Set-ShowMatch 7 '207333' '' @([pscustomobject]@{ rel = 'Season 01\Solitude - S02E02.mkv'; code = 'S02E03' }, [pscustomobject]@{ rel = 'Season 01\Solitude - S02E03.mkv'; code = 'S02E02' }) $false | Out-Null
    if ((Names) -cne $before -or [IO.File]::ReadAllText("$sub\Solitude - S02E02.mkv") -ne 'Solitude - S02E03.mkv') { Write-Host "FAIL swap: $(Names)"; $script:fail++ }

    # episodes Kodi did not recognize: only the ones already there at the last library update
    $script:mt.scan = (Get-Date).AddHours(1).ToString('yyyy-MM-dd HH:mm:ss'); $script:unmatched = $null
    $u = ConvertTo-Json -InputObject (Get-Data '/api/match/unmatched' $Req) -Depth 4 -Compress
    if ($u -notmatch '^\[\{"id":"7","title":"Solitude","files":\["Solitude \[x\] - S01E16 - TBA.mkv"\]\}\]$') { Write-Host "FAIL unmatched episodes: $u"; $script:fail++ }
    $script:mt.scan = (Get-Date).AddMinutes(-1).ToString('yyyy-MM-dd HH:mm:ss'); $script:unmatched = $null
    $u = ConvertTo-Json -InputObject (Get-Data '/api/match/unmatched' $Req) -Depth 4 -Compress
    if ($u -ne '[]') { Write-Host "FAIL a new file counted as unmatched: $u"; $script:fail++ }
    foreach ($d in (Get-DemoMatchOrders '207333').orders) { if ($d.rows.Count -ne 7) { Write-Host 'FAIL demo orders'; $script:fail++ } }
    $ReadOnlyServer = $true
    if ((Get-Data '/api/match/unmatched' $Req) -ne $NotFound) { Write-Host 'FAIL unmatched must not exist on the phone'; $script:fail++ }
    $ReadOnlyServer = $false
}
$Req.QueryString = @{ days = '90'; group = 'all'; q = '' }
Write-Host 'checked fix match'
# ---------------------------------------------------------------- history repair (additions missed by add-ons before 1.5.7)
& {
    $script:repairSql = @()
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:repairSql += $Sql
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos131')) }
        if ($Sql -match '^SHOW TABLES') { return ,@(,@('activity')) }
        if ($Sql -match '^SELECT detail') { return ,@(,@('movie', "Ocean's Eleven (2001)")) }
        if ($Sql -match "^SELECT 'movie'") {
            return ,@(@('movie', "Ocean's Eleven (2001)", '2026-11-25 10:00:00'), @('movie', 'Whalefall (2026)', '2026-11-29 21:00:00'),
                      @('episode', 'Reacher S03E01 - Persona Non Grata', '2026-11-29 22:00:00'), @('movie', 'Whalefall (2026)', '2026-11-29 21:00:00'),
                      @('movie', 'Bad Date', 'NULL'))
        }
        return ,@()
    }
    $n = Repair-AddedHistory
    $ins = @($script:repairSql | Where-Object { $_ -like 'INSERT*' })
    if ($n -ne 2 -or $ins.Count -ne 1 -or $ins[0] -notmatch "\('2026-11-29 21:00:00', 'added', 'Whalefall \(2026\)', 'movie'" -or
        $ins[0] -notmatch "'Reacher S03E01 - Persona Non Grata', 'episode'" -or $ins[0] -match 'Ocean') {
        Write-Host "FAIL Repair-AddedHistory ($n): $($ins -join ' / ')"; $script:fail++
    }
    if (-not ($script:repairSql | Where-Object { $_ -like "DELETE FROM kodi_shared.activity WHERE kind = 'added' AND detail = 'episode' AND item LIKE '% S0?E0?%'" })) {
        Write-Host 'FAIL Repair-AddedHistory did not remove the S0?E0? entries'; $script:fail++
    }
}
Write-Host 'checked history repair'
# ---------------------------------------------------------------- posters of removed titles (art_cache)
& {
    $script:artSql = @()
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:artSql += $Sql
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos131')) }
        if ($Sql -match '^SHOW TABLES') { return ,@(,@('art_cache')) }
        return ,@()
    }
    Update-ArtCache
    $ins = @($script:artSql | Where-Object { $_ -like 'INSERT INTO kodi_shared.art_cache*' })
    if ($ins.Count -ne 2 -or $ins[0] -notmatch "CONCAT_WS\(' ', m\.c00, CONCAT\('\(', NULLIF\(LEFT\(m\.premiered, 4\), ''\), '\)'\)\)" -or
        $ins[0] -notmatch "media_type = 'movie' AND a\.type = 'poster'" -or $ins[1] -notmatch "FROM myvideos131\.tvshow t" -or
        -not ($script:artSql | Where-Object { $_ -like 'DELETE FROM kodi_shared.art_cache WHERE seen <*' })) {
        Write-Host "FAIL Update-ArtCache: $($script:artSql -join ' / ')"; $script:fail++
    }
    $q = Get-ArtCacheSql 'x.item' 'x.kind'
    if ($q -notmatch "c\.title = LEFT\(x\.item, 255\)" -or $q -notmatch "x\.kind = 'episode' AND c\.kind = 'tvshow'" -or $q -notlike "*'\\%'*") {
        Write-Host "FAIL Get-ArtCacheSql: $q"; $script:fail++
    }
}
Write-Host 'checked removal posters'
# ---------------------------------------------------------------- what each TV plays, with its poster and fanart
& {
    $script:npSql = @()
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:npSql += $Sql
        if ($Sql -match '^SHOW DATABASES') { return ,@(,@('myvideos131')) }
        if ($Sql -match '^SHOW (TABLES|COLUMNS)') { return ,@(,@('x')) }
        if ($Sql -match '^SELECT name') {
            return ,@(@('KODI SALA', '', '21.2', 'myvideos131', '1.5.25', '2026-12-04 15:00', '0', "Ocean's Eleven (2001)", '10', '100', '0', '5', 'OK | helper last looked 10:00:00', '1', 'movie:7'),
                      @('KODI PAIS', '', '21.2', 'myvideos131', '1.5.25', '2026-12-04 15:00', '0', '', '0', '0', '0', '0', '', '', ''))
        }
        if ($Sql -match '^SELECT type, url FROM myvideos131\.art WHERE media_id = 7 AND media_type = ''movie''') {
            return ,@(@('poster', 'https://image.tmdb.org/t/p/original/p.jpg'), @('fanart', 'https://image.tmdb.org/t/p/original/f.jpg'))
        }
        return ,@()
    }
    $cl = Get-Clients
    if ($cl.Count -ne 2 -or $cl[0].np_open -ne 'movie:7' -or $cl[0].np_poster -ne 'https://image.tmdb.org/t/p/w154/p.jpg' -or
        $cl[0].np_fanart -ne 'https://image.tmdb.org/t/p/w1280/f.jpg' -or $cl[1].np_poster -or
        -not ($script:npSql | Where-Object { $_ -like "*CONCAT('tvshow:', t.idShow)*c.now_playing LIKE CONCAT(REPLACE(REPLACE(t.c00, '%', '\%'), '_', '\_'), ' S%')*" })) {
        Write-Host "FAIL Get-Clients playing art: $(ConvertTo-Json $cl -Compress)"; $script:fail++
    }
}
Write-Host 'checked playing art'
# ---------------------------------------------------------------- slow query log left from the diagnostics
& {
    $script:dgSql = @(); $script:meta = @{ slowlog_until = (Get-Date).AddHours(5).ToString('yyyy-MM-dd HH:mm:ss'); slowlog_prev = '' }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:dgSql += $Sql
        if ($Sql -match "^SELECT v FROM kodi_shared.meta WHERE k = '(\w+)'") { $v = $script:meta[$Matches[1]]; if ($v) { return ,@(,@($v)) } else { return ,@() } }
        if ($Sql -match "^INSERT INTO kodi_shared.meta \(k, v\) VALUES \('(\w+)', '([^']*)'\)") { $script:meta[$Matches[1]] = $Matches[2]; return ,@() }
        if ($Sql -match '^SELECT @@GLOBAL') { return ,@(,@('0', '10.000000', 'FILE')) }
        return ,@()
    }
    # A slow query log still due (left from the diagnostics of setup 1.5.37 to 1.5.41): on, previous settings kept.
    $on = Update-SlowLog
    $set = @($script:dgSql | Where-Object { $_ -like 'SET GLOBAL log_output*' })
    if (-not $on -or $script:meta.slowlog_prev -ne '0/10.000000/FILE' -or $set.Count -ne 1 -or $set[0] -notmatch "log_output = 'FILE,TABLE'.*long_query_time = 0\.5.*slow_query_log = 1") {
        Write-Host "FAIL Update-SlowLog on: $($set -join ' ; ')"; $script:fail++
    }
    # When the time is up the previous settings are put back, once.
    $script:dgSql = @(); $script:meta.slowlog_until = (Get-Date).AddHours(-1).ToString('yyyy-MM-dd HH:mm:ss')
    $on = Update-SlowLog
    $back = @($script:dgSql | Where-Object { $_ -like 'SET GLOBAL slow_query_log*' })
    if ($on -or $back.Count -ne 1 -or $back[0] -notmatch "slow_query_log = 0; SET GLOBAL long_query_time = 10\.000000; SET GLOBAL log_output = 'FILE'" -or $script:meta.slowlog_prev) {
        Write-Host "FAIL Update-SlowLog restore: $($script:dgSql -join ' ; ')"; $script:fail++
    }
    $script:dgSql = @(); Update-SlowLog | Out-Null
    if ($script:dgSql | Where-Object { $_ -like 'SET GLOBAL*' }) { Write-Host 'FAIL Update-SlowLog changed settings again'; $script:fail++ }
    # Already recording as wanted: nothing is set again.
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:dgSql += $Sql
        if ($Sql -match "^SELECT v FROM kodi_shared.meta WHERE k = 'slowlog_until'") { return ,@(,@((Get-Date).AddHours(3).ToString('yyyy-MM-dd HH:mm:ss'))) }
        if ($Sql -match "^SELECT v FROM kodi_shared.meta WHERE k = 'slowlog_prev'") { return ,@(,@('0/10.000000/FILE')) }
        if ($Sql -match '^SELECT @@GLOBAL') { return ,@(,@('1', '0.500000', 'FILE,TABLE')) }
        return ,@()
    }
    $script:dgSql = @()
    if (-not (Update-SlowLog) -or ($script:dgSql | Where-Object { $_ -like 'SET GLOBAL*' })) { Write-Host "FAIL Update-SlowLog set again while already on: $($script:dgSql -join ' ; ')"; $script:fail++ }
}
Write-Host 'checked slow query log'
# ---------------------------------------------------------------- disk forecast, last 7 days, up next (setup 1.5.46)
& {
    # The trend: free space going down 100 bytes a day.
    $t = Get-DiskTrend @(@(-10.0, 1000.0), @(-5.0, 500.0), @(0.0, 0.0))
    if ([math]::Abs($t - 100) -gt 0.001) { Write-Host "FAIL Get-DiskTrend: $t"; $script:fail++ }
    if ($null -ne (Get-DiskTrend @(,@(0.0, 5.0)))) { Write-Host 'FAIL Get-DiskTrend with one point'; $script:fail++ }

    # 11 days of measurements, 10 GB less a day, 500 GB free now: full in 50 days. The snapshot is saved first.
    $script:dkSql = @()
    function Get-MediaDrives { return ,@([pscustomobject]@{ drive = 'G:'; free = [int64]500GB; total = [int64]4000GB }) }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        $script:dkSql += $Sql
        if ($Sql -like 'SHOW TABLES*disk_space*') { return ,@(,@('disk_space')) }
        if ($Sql -like 'SELECT DATEDIFF(day, CURDATE())*') {
            return ,@(-10..0 | ForEach-Object { ,@("$_", "$([int64]500GB - [int64]10GB * $_)", (Get-Date).AddDays($_).ToString('yyyy-MM-dd')) })
        }
        return ,@()
    }
    $f = Get-DiskForecast
    if ($f.Count -ne 1 -or $f[0].full_in_days -ne 50 -or $f[0].days -ne 10 -or $f[0].per_week -ne [int64]70GB -or
        -not ($script:dkSql | Where-Object { $_ -like "REPLACE INTO kodi_shared.disk_space*'G:', $([int64]500GB), $([int64]4000GB))" })) {
        Write-Host "FAIL Get-DiskForecast: $(ConvertTo-Json $f -Compress) / $($script:dkSql -join ' ; ')"; $script:fail++
    }
    # Only 3 days measured: no forecast yet.
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -like 'SHOW TABLES*disk_space*') { return ,@(,@('disk_space')) }
        if ($Sql -like 'SELECT DATEDIFF(day, CURDATE())*') { return ,@(-3..0 | ForEach-Object { ,@("$_", '1000', (Get-Date '2026-12-04').AddDays($_).ToString('yyyy-MM-dd')) }) }
        return ,@()
    }
    $f = Get-DiskForecast
    if ($null -ne $f[0].full_in_days -or $null -ne $f[0].per_week -or $f[0].since -ne '2026-12-01') { Write-Host "FAIL Get-DiskForecast too soon: $(ConvertTo-Json $f -Compress)"; $script:fail++ }

    # Last 7 days.
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -like "SELECT IFNULL(SUM(kind = 'added'*") { return ,@(,@('3', '11', '2', '9', '41400')) }
        if ($Sql -like 'SELECT IFNULL(SUM(tbl*') { return ,@(,@('1', '6')) }
        if ($Sql -like 'SELECT REGEXP_REPLACE*') { return ,@(,@('Reacher', '4')) }
        if ($Sql -like 'SHOW TABLES*disk_space*') { return ,@(,@('disk_space')) }
        if ($Sql -like 'SELECT SUM(n.free_bytes*') { return ,@(,@('-48318382080', '7')) }
        return ,@()
    }
    $w = Get-WeekSummary $true
    if ($w.added_episodes -ne 11 -or $w.watched_episodes -ne 9 -or $w.hours -ne 11.5 -or $w.removed_episodes -ne 6 -or
        $w.top_show.show -ne 'Reacher' -or $w.space.change -ne -48318382080 -or $w.space.days -ne 7) {
        Write-Host "FAIL Get-WeekSummary: $(ConvertTo-Json $w -Compress -Depth 4)"; $script:fail++
    }

    # Up next: the regular expression reaches MariaDB intact, and one show is still a list in JSON.
    $sql = Get-UpNextSql 'myvideos131'
    if ($sql -notmatch [regex]::Escape("' S[0-9]+E[0-9]+( - .*)?$'") -or $sql -notmatch 'ROW_NUMBER\(\) OVER' -or $sql -notmatch 'INTERVAL 60 DAY') {
        Write-Host "FAIL Get-UpNextSql: $sql"; $script:fail++
    }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -like 'SHOW TABLES*activity*') { return ,@(,@('activity')) }
        if ($Sql -like 'SELECT t.c00*') { return ,@(,@('Reacher', '4', '03', '03', 'Ghosts', '2026-12-06 22:10', '5', '')) }
        return ,@()
    }
    $un = Get-UpNext 'myvideos131'
    $json = ConvertTo-Json @{ up_next = $un } -Compress
    if ($json -notlike '{"up_next":`[{*"show":"Reacher"*}`]}') { Write-Host "FAIL Get-UpNext: $json"; $script:fail++ }
}
Write-Host 'checked disk forecast, last 7 days and up next'

# ---------------------------------------------------------------- which TV had each address (setup 1.5.88)
& {
    $script:addrSql = @(); $script:periods = @(); $script:tvs = @(); $script:hist = @(); $script:watched = @(); $script:noTable = $false
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -like 'SHOW TABLES*client_addresses*') { return ,@(if (-not $script:noTable) { ,@('client_addresses') }) }
        if ($Sql -like 'SELECT a.ip*') { return ,$script:periods }
        if ($Sql -like 'SELECT device_id*') { return ,$script:tvs }
        if ($Sql -like 'SELECT h.client*') { return ,$script:hist }
        if ($Sql -like 'SELECT client, DATE_FORMAT*') { return ,$script:watched }
        if ($Sql -like '*client_addresses*' -or $Sql -like '*kodi_shared.activity*') { $script:addrSql += $Sql; return ,@() }
        throw "unexpected $Sql"
    }
    function Check([string]$What, $Got, $Want) { if ("$Got" -ne "$Want") { Write-Host "FAIL addresses, ${What}: '$Got' instead of '$Want'"; $script:fail++ } }
    $inserts = { @($script:addrSql | Where-Object { $_ -like '*INSERT INTO kodi_shared.client_addresses*' }) }

    # An address two TVs had, one after the other: each entry goes to the TV of its time, or the nearest.
    $script:periods = @(@('192.0.2.7', 'A', '2026-12-01 10:00:00', '2026-12-05 10:00:00', 'Room A', 'seen'),
                        @('192.0.2.7', 'B', '2026-12-10 10:00:00', '2026-12-20 10:00:00', 'Room B', 'seen'))
    $book = Get-AddressBook
    foreach ($t in @(@('2026-12-03 09:00', 'A'), @('2026-11-01 09:00', 'A'), @('2026-12-06 09:00', 'A'), @('2026-12-09 09:00', 'B'), @('2026-12-15 09:00', 'B'), @('2026-12-22 09:00', 'B'))) {
        Check "TV at $($t[0])" (Find-AddressTv $book 'kodi@192.0.2.7' $t[0]).device $t[1]
    }
    foreach ($c in 'PC', 'root@localhost', 'kodi@192.0.2.99', '') { if (Find-AddressTv $book $c '2026-12-03 09:00') { Write-Host "FAIL addresses: a TV for '$c'"; $script:fail++ } }

    # Check-ins: same TV extends its period; back on an address another TV used, a new period; nothing new, nothing written.
    $script:tvs = @(@('A', 'Room A', '192.0.2.7', '2026-12-21 08:00:00'), @('B', 'Room B', '192.0.2.8', '2026-12-21 08:00:00'))
    Update-ClientAddresses
    $i = & $inserts
    Check 'periods written' $i.Count 2
    if ("$($i[0])" -notlike "*'192.0.2.7', 'A', '2026-12-21 08:00:00', '2026-12-21 08:00:00', 'Room A', 'seen'*") { Write-Host "FAIL addresses, back on an address: $($i[0])"; $script:fail++ }
    $script:addrSql = @(); $script:tvs = @(,@('B', 'Room B', '192.0.2.7', '2026-12-21 08:00:00'))
    Update-ClientAddresses
    if ("$(& $inserts)" -notlike "*'B', '2026-12-10 10:00:00', '2026-12-21 08:00:00'*") { Write-Host "FAIL addresses, period extended: $(& $inserts)"; $script:fail++ }
    $script:addrSql = @(); $script:tvs = @(@('B', 'Room B', '192.0.2.7', '2026-12-20 10:00:00'), @('C', 'No address', '', '2026-12-21 08:00:00'))
    Update-ClientAddresses
    Check 'nothing new' (& $inserts).Count 0

    # Watched per TV: the old and the new address of one TV are one line; an unknown address stays apart.
    $script:periods = @(@('192.0.2.7', 'A', '2026-12-01 10:00:00', '2026-12-05 10:00:00', 'Room A', 'manual'), @('192.0.2.8', 'A', '2026-12-10 10:00:00', '2026-12-20 10:00:00', 'Room A', 'seen'))
    $script:watched = @(@('kodi@192.0.2.9', '2026-12-02 20:00', '0', '1'), @('kodi@192.0.2.7', '2026-12-02 20:00', '1', '2'), @('kodi@192.0.2.8', '2026-12-12 20:00', '3', '4'))
    $by = Get-WatchedByTv '1 = 1'
    Check 'watched per TV' (@($by | ForEach-Object { "$($_.tv)=$($_.movies)+$($_.episodes)" }) -join ',') 'Room A=4+6,=0+1'
    $rows = @([pscustomobject]@{ client = 'kodi@192.0.2.7'; ts = '2026-12-02 20:00' }, [pscustomobject]@{ client = 'PC'; ts = '2026-12-02 20:00' })
    Add-TvNames $rows
    Check 'names in the history' "$($rows[0].tv)|$($rows[1].tv)" 'Room A|'

    # Old addresses: only those no TV checked in from; the choice stays changeable, and only listed addresses and known TVs count.
    $script:hist = @(@('kodi@192.0.2.8', '2026-12-10 10:00:00', '2026-12-20 10:00:00', '9'), @('kodi@192.0.2.9', '2026-12-02 20:00:00', '2026-12-03 20:00:00', '4'),
                     @('kodi@192.0.2.7', '2026-12-01 10:00:00', '2026-12-05 10:00:00', '3'))
    Check 'old addresses' (@(Get-OldAddresses | ForEach-Object { $_ } | ForEach-Object { "$($_.ip)=$($_.device)" }) -join ',') '192.0.2.9=,192.0.2.7=A'
    $script:addrSql = @(); $script:tvs = @(,@('A', 'Room A'))
    Set-AddressTv @([pscustomobject]@{ ip = '192.0.2.9'; device = 'A' }) | Out-Null
    if ("$(& $inserts)" -notlike "START TRANSACTION; DELETE*'192.0.2.9'*source = 'manual'; INSERT*'192.0.2.9', 'A', '2026-12-02 20:00:00', '2026-12-03 20:00:00', 'Room A', 'manual'*COMMIT") { Write-Host "FAIL addresses, choice: $(& $inserts)"; $script:fail++ }
    $script:addrSql = @()
    Set-AddressTv @([pscustomobject]@{ ip = '192.0.2.7'; device = '' }) | Out-Null
    Check 'choice undone' "$((& $inserts).Count)|$($script:addrSql[0])" "0|DELETE FROM kodi_shared.client_addresses WHERE ip = '192.0.2.7' AND source = 'manual'"
    $script:addrSql = @()
    foreach ($bad in @(@('192.0.2.8', 'A'), @("x' OR '1", 'A'), @('192.0.2.9', 'Z'))) {
        $threw = $false; try { Set-AddressTv @([pscustomobject]@{ ip = $bad[0]; device = $bad[1] }) | Out-Null } catch { $threw = $true }
        if (-not $threw -or $script:addrSql.Count) { Write-Host "FAIL addresses: accepted $($bad -join ' / ')"; $script:fail++ }
    }

    # Before the setup created the table: addresses as before, nothing fails.
    $script:noTable = $true; $script:addrSql = @()
    Update-ClientAddresses; Add-TvNames $rows
    Check 'without the table' "$($rows[0].tv)|$($script:addrSql.Count)|$((Get-OldAddresses).Count)" '|0|0'
}
Write-Host 'checked which TV had each address'

# ---------------------------------------------------------------- download history (setup 1.5.54)
& {
    function Get-DashConfig { [pscustomobject]@{ radarr = [pscustomobject]@{ url = 'http://r'; key = 'k' }; sonarr = [pscustomobject]@{ url = 'http://s'; key = 'k' }; tmdb = [pscustomobject]@{ key = 't' } } }
    # A poster still missing (N, not in the library yet) is asked to TMDB by title and year, and kept in art_cache.
    $script:tmdbAsked = @(); $script:artSql = @()
    function Invoke-Tmdb([string]$Path) { $script:tmdbAsked += $Path; [pscustomobject]@{ results = @([pscustomobject]@{ poster_path = '/n.jpg' }) } }
    function Get-VideoDb { 'myvideos131' }
    # A library folder with a new movie Kodi has not added yet (N), one it has (M), an episode and an old file.
    # Inside the repository: the runner's TEMP has a short (8.3) name that file listings expand.
    $lf = Join-Path $repo ('.ksl-dh-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path "$lf\MOVIES\N (2026)", "$lf\MOVIES\M (2025)", "$lf\TV\S\Season 1", "$lf\MOVIES\Old (2001)" -Force | Out-Null
    Set-Content "$lf\MOVIES\N (2026)\N.2026.2160p.mkv" 'x'; Set-Content "$lf\MOVIES\M (2025)\m.mkv" 'x'; Set-Content "$lf\TV\S\Season 1\S.S01E03.mkv" 'x'
    Set-Content "$lf\MOVIES\Old (2001)\old.mkv" 'x'; foreach ($p in "$lf\MOVIES\Old (2001)\old.mkv", "$lf\MOVIES\Old (2001)") {
        (Get-Item -LiteralPath $p).CreationTime = (Get-Date).AddDays(-90); (Get-Item -LiteralPath $p).LastWriteTime = (Get-Date).AddDays(-90) }
    function Get-Shares { @($lf) }
    function Update-ArtCache { }
    # Movies come from our record of what entered the library: M is still in it (poster, 1080p), G was removed.
    $when = { param($h) (Get-Date).AddHours(-$h).ToString('yyyy-MM-dd HH:mm') }
    function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
        if ($Sql -like "*FROM kodi_shared.activity WHERE kind = 'watched' AND detail = 'movie'*") { return ,@(,@('G (2020)', '2026-12-01')) }
        if ($Sql -like '*FROM kodi_shared.activity*') {
            if ($Sql -notlike "*kind = 'added' AND detail = 'movie'*" -or $Sql -notlike '*INTERVAL 30 DAY*') { throw "unexpected $Sql" }
            return ,@(@((& $when 50), 'M (2025)'), @((& $when 120), 'G (2020)'))
        }
        if ($Sql -like '*movie_view*') { return ,@(,@('M (2025)', "nfs://pc/$(Split-Path $lf -Leaf)/MOVIES/M (2025)/", 'm.mkv', 'image://https%3a%2f%2fimage.tmdb.org%2ft%2fp%2foriginal%2fp.jpg/', '1080')) }
        if ($Sql -like '*episode_view*') { return ,@() }
        if ($Sql -like 'INSERT INTO kodi_shared.art_cache*') { $script:artSql += $Sql; return ,@() }
        if ($Sql -like '*art_cache*') { return ,@(,@('G (2020)', 'image://https%3a%2f%2fimage.tmdb.org%2ft%2fp%2foriginal%2fg.jpg/')) }
        throw "unexpected $Sql"
    }
    function Invoke-Arr([string]$Service, [string]$Path, [string]$Method = 'GET', $Body = $null, [int]$TimeoutSec = 8) {
        $ago = { param($h) (Get-Date).AddHours(-$h).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
        if ($Service -eq 'radarr' -and $Path -eq '/api/v3/movie') { return [pscustomobject]@{ id = 7; title = 'F'; year = 2024; images = @() } }
        if ($Service -eq 'radarr' -and $Path -like '/api/v3/history?page=1*eventType=4') {
            # Radarr is asked only for failures; one is older than the period.
            return [pscustomobject]@{ records = @(
                [pscustomobject]@{ eventType = 'downloadFailed'; movieId = 7; date = (& $ago 140); sourceTitle = 'F.2024'
                                   quality = [pscustomobject]@{ quality = [pscustomobject]@{ name = 'WEBDL-720p' } }; data = [pscustomobject]@{ message = 'bad' } }
                [pscustomobject]@{ eventType = 'downloadFailed'; movieId = 7; date = (& $ago 2000); sourceTitle = 'Old'; data = [pscustomobject]@{} }) }
        }
        if ($Service -ne 'sonarr' -or $Path -notlike '/api/v3/history/since?date=*') { throw "unexpected $Service $Path" }
        & {
            [pscustomobject]@{ eventType = 'grabbed'; downloadId = 'C'; date = (& $ago 101); data = [pscustomobject]@{ size = '1000' } }
            [pscustomobject]@{ eventType = 'downloadFolderImported'; downloadId = 'C'; date = (& $ago 100); sourceTitle = 'S.S01E02'
                               quality = [pscustomobject]@{ quality = [pscustomobject]@{ name = 'WEBDL-1080p' } }; data = [pscustomobject]@{}
                               series = [pscustomobject]@{ title = 'S'; images = @() }; episode = [pscustomobject]@{ seasonNumber = 1; episodeNumber = 2; title = 'Two' } }
        }
    }
    $h = ConvertTo-Json -InputObject (Get-ArrHistory 30) -Depth 6 | ConvertFrom-Json
    $got = @($h.items | ForEach-Object { "$($_.kind)|$($_.title)|$($_.sub)|$($_.quality)|$($_.size)|$($_.ok)|$($_.reason)|$([bool]$_.poster)" }) -join ';'
    $want = 'movie|N (2026)|Movie - not in the library yet (added at the next library update on a TV)|2160p|3|True||True;movie|M (2025)|Movie|1080p|3|True||True;episode|S|S01E02 - Two|WEBDL-1080p|1000|True||False;movie|G (2020)|Movie - watched 2026-12-01, no longer in the library||0|True||True;movie|F (2024)||WEBDL-720p|0|False|bad|False'
    if ($got -ne $want) { Write-Host "FAIL Get-ArrHistory: $got"; $script:fail++ }
    Remove-Item -LiteralPath $lf -Recurse -Force
    if (($script:tmdbAsked -join ';') -ne '/search/movie?query=N&year=2026') { Write-Host "FAIL TMDB poster search: $($script:tmdbAsked -join ';')"; $script:fail++ }
    if ($script:artSql.Count -ne 1 -or $script:artSql[0] -notlike "*'N (2026)'*'https://image.tmdb.org/t/p/original/n.jpg'*") { Write-Host "FAIL poster kept in art_cache: $($script:artSql -join ';')"; $script:fail++ }
    if ($h.radarr.error -or $h.sonarr.error -or $h.library_error) { Write-Host "FAIL Get-ArrHistory error: $($h.radarr.error) $($h.sonarr.error) $($h.library_error)"; $script:fail++ }
    $one = ConvertTo-Json -InputObject (Get-DemoArrHistory 1) -Depth 6 | ConvertFrom-Json
    Assert-List $one 'items' 'demo download history, 1 day'
}
Write-Host 'checked download history'

# ---------------------------------------------------------------- downloads added by hand
. (Join-Path $repo 'pc\ManualDownloads.ps1')
& {
    $kinds = @((Get-ManualLinkKind @('magnet:?xt=urn:btih:abc')), (Get-ManualLinkKind @('https://x.org/a.torrent')),
               (Get-ManualLinkKind @('https://www.rtp.pt/play/p1/ruido')),
               (Get-ManualLinkKind @('https://rapidgator.net/file/1/a.part1.rar', 'https://nitroflare.com/view/2/a.part2.rar'))) -join ','
    if ($kinds -ne 'torrent,torrent,video,files') { Write-Host "FAIL link kinds: $kinds"; $script:fail++ }
    foreach ($bad in @(@('ftp://x/y'), @('https://a.b/c d'), @('https://www.rtp.pt/a', 'https://www.rtp.pt/b'))) {
        $threw = $false; try { Get-ManualLinkKind $bad | Out-Null } catch { $threw = $true }
        if (-not $threw) { Write-Host "FAIL link accepted: $($bad -join ' ')"; $script:fail++ }
    }
    $drm = Get-YtDlpFailure 'ERROR: [RTP] 1495614: No video formats found!; please report this issue on https://github.com/yt-dlp/yt-dlp/issues?q= , filling out the appropriate issue template.' 'https://www.rtp.pt/play/p17247/e972865/ruido'
    if ($drm -notlike 'The site protects this video (DRM)*') { Write-Host "FAIL DRM message: $drm"; $script:fail++ }
    $other = Get-YtDlpFailure 'ERROR: [generic] Unable to download webpage: HTTP Error 404' 'https://x.org/v'
    if ($other -ne 'yt-dlp: [generic] Unable to download webpage: HTTP Error 404') { Write-Host "FAIL yt-dlp message: $other"; $script:fail++ }
    $plain = ConvertTo-PlainTitle ("Ru" + [char]0xED + "do: O Fim's Dia")
    if ($plain -ne 'Ruido O Fims Dia') { Write-Host "FAIL plain title: $plain"; $script:fail++ }

    $mdTmp = Join-Path $repo ('tests\md-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Path $mdTmp, "$mdTmp\jd\folderwatch" | Out-Null
    $script:MdRoot = Join-Path $mdTmp 'downloads'; $script:MdJobsFile = Join-Path $mdTmp 'jobs.json'; $script:MdTools = Join-Path $mdTmp 'tools'
    $script:arrCalls = New-Object System.Collections.Generic.List[string]
    $script:pushBody = $null; $script:cmdBody = $null
    function Get-DashConfig { [pscustomobject]@{ radarr = [pscustomobject]@{ url = 'http://r'; key = 'k' }; sonarr = [pscustomobject]@{ url = 'http://s'; key = 'k' } } }
    function Get-JDownloader { @{ dir = "$mdTmp\jd"; watch = "$mdTmp\jd\folderwatch"; watching = $true } }
    function Invoke-Arr([string]$Service, [string]$Path, [string]$Method = 'GET', $Body = $null, [int]$TimeoutSec = 8) {
        $script:arrCalls.Add("$Service $Method $Path")
        switch -Regex ($Path) {
            '^/api/v3/series/lookup' { return [pscustomobject]@{ id = 3; title = 'Ruido'; year = 2025; tvdbId = 77; images = @() } }
            '^/api/v3/episode\?' { return @([pscustomobject]@{ id = 501; episodeNumber = 3; title = 'Tres' }, [pscustomobject]@{ id = 502; episodeNumber = 4; title = '' }) }
            '^/api/v3/episode/monitor' { return $null }
            '^/api/v3/movie/editor' { return $null }
            '^/api/v3/release/push' { $script:pushBody = $Body; return [pscustomobject]@{ rejected = $false; rejections = @() } }
            '^/api/v3/command$' { $script:cmdBody = $Body; return [pscustomobject]@{ id = 42 } }
            '^/api/v3/command/42' { return [pscustomobject]@{ status = 'completed' } }
            default { return $null }
        }
    }
    $hits = @(Find-ManualTarget 'series' 'ruido')
    if ($hits.Count -ne 1 -or -not $hits[0].in_arr -or $hits[0].ext -ne 77) { Write-Host "FAIL series lookup: $($hits | ConvertTo-Json -Compress)"; $script:fail++ }

    # torrent: pushed to Sonarr with a release name it parses, and the episode monitored
    $msg = Add-ManualDownload ([pscustomobject]@{ links = 'magnet:?xt=urn:btih:abc'; target = [pscustomobject]@{ kind = 'series'; id = 3; title = 'Ruido'; year = 2025; ext = 77 }; season = 1; episode = 3; quality = '1080p WEB-DL' })
    if ($script:pushBody.title -ne 'Ruido.S01E03.1080p.WEB-DL' -or $script:pushBody.magnetUrl -ne 'magnet:?xt=urn:btih:abc' -or $script:pushBody.tvdbId -ne 77) { Write-Host "FAIL release push: $($script:pushBody | ConvertTo-Json -Compress)"; $script:fail++ }
    if (-not ($script:arrCalls -contains 'sonarr PUT /api/v3/episode/monitor')) { Write-Host 'FAIL episode not monitored before the push'; $script:fail++ }
    if ($msg -notlike 'Ruido S01E03 - Tres: Sent to*') { Write-Host "FAIL push message: $msg"; $script:fail++ }

    # file hosts: a crawljob for JDownloader, then imported once a video has been still for 2 minutes
    Add-ManualDownload ([pscustomobject]@{ links = "https://rapidgator.net/file/1/a.part1.rar`nhttps://rapidgator.net/file/2/a.part2.rar"; target = [pscustomobject]@{ kind = 'series'; id = 3; title = 'Ruido'; year = 2025; ext = 77 }; season = 1; episode = 4 }) | Out-Null
    $crawl = @(Get-ChildItem "$mdTmp\jd\folderwatch" -Filter *.crawljob)
    $cj = if ($crawl) { Get-Content $crawl[0].FullName -Raw | ConvertFrom-Json } else { $null }
    if (-not $cj -or $cj[0].text -notmatch 'part1' -or $cj[0].text -notmatch 'part2' -or -not (Test-Path $cj[0].downloadFolder) -or $cj[0].extractAfterDownload -ne 'TRUE') { Write-Host "FAIL crawljob: $($crawl.Count)"; $script:fail++ }
    $jobs = @(Get-ManualJobList)
    $fj = $jobs | Where-Object { $_.how -eq 'files' }
    'video' | Set-Content (Join-Path $fj.dir 'Ruido.S01E04.mkv')
    Update-ManualJob $fj
    if ($fj.state -ne 'downloading' -or -not $fj.stable) { Write-Host "FAIL files job first look: $($fj.state) $($fj.stable)"; $script:fail++ }
    $fj.stable = ($fj.stable -split '@')[0] + '@' + (Get-Date).AddMinutes(-3).ToString('s')
    Update-ManualJob $fj
    if ($fj.state -ne 'importing' -or $script:cmdBody.name -ne 'DownloadedEpisodesScan' -or $script:cmdBody.path -ne $fj.dir -or $script:cmdBody.importMode -ne 'Move') { Write-Host "FAIL import started: $($fj.state) $($script:cmdBody | ConvertTo-Json -Compress)"; $script:fail++ }
    Remove-Item (Join-Path $fj.dir 'Ruido.S01E04.mkv')            # Sonarr moved it into the library
    Update-ManualJob $fj
    if ($fj.state -ne 'done' -or (Test-Path $fj.dir)) { Write-Host "FAIL files job done: $($fj.state)"; $script:fail++ }
    Save-ManualJobList $jobs
    $list = ConvertTo-Json -InputObject (Get-ManualDownloads) -Depth 5 | ConvertFrom-Json
    Assert-List $list 'jobs' 'manual downloads'
    if (@($list.jobs).Count -ne 2) { Write-Host "FAIL manual downloads listed: $(@($list.jobs).Count)"; $script:fail++ }
    $one = ConvertTo-Json -InputObject (Remove-ManualDownload ($jobs | Where-Object { $_.how -eq 'torrent' }).id) | ConvertFrom-Json
    if (@(Get-ManualJobList).Count -ne 1) { Write-Host 'FAIL remove'; $script:fail++ }
    Assert-List (ConvertTo-Json -InputObject (Get-DemoManualDownloads) -Depth 5 | ConvertFrom-Json) 'jobs' 'demo manual downloads'

    # JDownloader's local API: the query string, its errors in the list, and removals kept in step both ways
    function Invoke-RestMethod { param($Uri, $TimeoutSec) $script:jdUri = $Uri; return [pscustomobject]@{ data = @([pscustomobject]@{ uuid = 1 }) } }
    $one = @(Invoke-JdApi 3128 'downloadsV2/removeLinks' @([long[]]@(), [long[]]@(7, 8)))
    if ($script:jdUri -ne 'http://127.0.0.1:3128/downloadsV2/removeLinks?%5B%5D&%5B7%2C8%5D' -or $one.Count -ne 1) { Write-Host "FAIL JDownloader API call: $script:jdUri"; $script:fail++ }
    Remove-Item Function:\Invoke-RestMethod
    function Get-JDownloader { @{ dir = "$mdTmp\jd"; watch = "$mdTmp\jd\folderwatch"; watching = $true; api = 3128 } }
    $script:jdLinks = @(); $script:jdPk = @(); $script:jdCalls = New-Object System.Collections.Generic.List[string]
    function Invoke-JdApi([int]$Port, [string]$Path, [object[]]$Params = @()) {
        $shown = foreach ($p in $Params) { if ($p -is [System.Array]) { '[' + (@($p) -join ',') + ']' } else { ConvertTo-Json -InputObject $p -Compress } }
        $script:jdCalls.Add("$Path " + (@($shown) -join ' '))
        switch ($Path) { 'downloadsV2/queryPackages' { $script:jdPk } 'downloadsV2/queryLinks' { $script:jdLinks } default { } }
    }
    Add-ManualDownload ([pscustomobject]@{ links = 'https://rapidgator.net/file/9/b.mkv'; target = [pscustomobject]@{ kind = 'series'; id = 3; title = 'Ruido'; year = 2025; ext = 77 }; season = 1; episode = 4 }) | Out-Null
    $jobs = @(Get-ManualJobList); $fj = $jobs | Where-Object { $_.how -eq 'files' -and $_.state -eq 'downloading' }
    $script:jdPk = @([pscustomobject]@{ uuid = 55; name = "KSL $($fj.id) Ruido" }, [pscustomobject]@{ uuid = 66; name = 'KSL 1-other Ruido' })
    $script:jdLinks = @([pscustomobject]@{ status = 'Infringing file: Not downloadable via Real-Debrid'; finished = $false; running = $false; bytesLoaded = 0; bytesTotal = 100 })
    Update-ManualJob $fj $jobs
    if ($fj.problem -ne '1' -or $fj.message -notlike 'JDownloader: Infringing file*' -or $script:jdCalls[-1] -notmatch '"packageUUIDs":\[55\]') { Write-Host "FAIL JDownloader error: $($fj.problem) $($fj.message) $($script:jdCalls[-1])"; $script:fail++ }
    $script:jdLinks = @([pscustomobject]@{ status = 'Temporarily unavailable'; finished = $false; running = $false; bytesLoaded = 0; bytesTotal = 100; eta = 1150 })
    Update-ManualJob $fj $jobs
    if ($fj.problem -or $fj.message -ne 'JDownloader: Temporarily unavailable, tries again in 19:10') { Write-Host "FAIL JDownloader waiting: $($fj.problem) $($fj.message)"; $script:fail++ }
    $script:jdLinks = @([pscustomobject]@{ status = 'Downloading'; finished = $false; running = $true; bytesLoaded = 25; bytesTotal = 100; eta = 90 })
    Update-ManualJob $fj $jobs
    if ($fj.problem -or $fj.pct -ne '25' -or $fj.eta -ne '01:30') { Write-Host "FAIL JDownloader progress: $($fj.problem) $($fj.pct) $($fj.eta) $($fj.message)"; $script:fail++ }
    $script:jdLinks = @([pscustomobject]@{ status = 'Finished'; finished = $true; running = $false; bytesLoaded = 100; bytesTotal = 100; extractionStatus = 'ERROR_CRC' })
    Update-ManualJob $fj $jobs
    if ($fj.problem -ne '1' -or $fj.message -notlike 'JDownloader could not extract it (ERROR_CRC)*') { Write-Host "FAIL extraction error: $($fj.problem) $($fj.message)"; $script:fail++ }
    $script:jdLinks = @([pscustomobject]@{ status = 'Finished'; finished = $true; running = $false; bytesLoaded = 100; bytesTotal = 100; extractionStatus = 'RUNNING' })
    'video' | Set-Content (Join-Path $fj.dir 'b.mkv'); $fj.stable = 'x@2000-01-01T00:00:00'
    Update-ManualJob $fj $jobs
    if ($fj.state -ne 'downloading' -or $fj.message -ne 'JDownloader: extracting' -or $fj.stable) { Write-Host "FAIL extracting: $($fj.state) $($fj.message)"; $script:fail++ }
    Remove-Item (Join-Path $fj.dir 'b.mkv')
    if ((Split-Path $fj.dir -Leaf) -notmatch '^Ruido S01E04.* - [0-9a-f]{6}$') { Write-Host "FAIL job folder name: $($fj.dir)"; $script:fail++ }
    Save-ManualJobList $jobs
    $script:jdCalls.Clear()
    $msg = Remove-ManualDownload $fj.id
    if ($msg -ne 'Removed here and in JDownloader.' -or -not ($script:jdCalls | Where-Object { $_ -eq 'downloadsV2/removeLinks [] [55]' })) { Write-Host "FAIL remove in JDownloader: $msg $($script:jdCalls -join ' / ')"; $script:fail++ }
    Add-ManualDownload ([pscustomobject]@{ links = 'https://rapidgator.net/file/9/b.mkv'; target = [pscustomobject]@{ kind = 'series'; id = 3; title = 'Ruido'; year = 2025; ext = 77 }; season = 1; episode = 4 }) | Out-Null
    $jobs = @(Get-ManualJobList); $fj = $jobs | Where-Object { $_.how -eq 'files' -and $_.state -eq 'downloading' }
    $fj.seen = '1'; $script:jdPk = @(); Save-ManualJobList $jobs
    $list = Get-ManualDownloads
    if (@($list.jobs | Where-Object { $_.id -eq $fj.id }).Count -or @(Get-ManualJobList | Where-Object { $_.id -eq $fj.id }).Count -or (Test-Path $fj.dir)) { Write-Host 'FAIL removed in JDownloader still listed'; $script:fail++ }

    # the downloads folder chosen in the dashboard: a "Kodi Shared Library" folder inside it
    $script:cfgStore = [pscustomobject]@{ radarr = [pscustomobject]@{ url = 'http://r'; key = 'k' }; sonarr = [pscustomobject]@{ url = 'http://s'; key = 'k' } }
    function Get-DashConfig { $script:cfgStore }
    function Save-DashConfig($Config) { $script:cfgStore = $Config }
    $threw = $false; try { Set-ManualFolder '\\server\share' | Out-Null } catch { $threw = $true }
    if (-not $threw) { Write-Host 'FAIL network folder accepted'; $script:fail++ }
    $mine = Join-Path $mdTmp 'My Downloads'
    Set-ManualFolder $mine | Out-Null
    if ((Get-MdRoot) -ne (Join-Path $mine 'Kodi Shared Library')) { Write-Host "FAIL chosen folder: $(Get-MdRoot)"; $script:fail++ }
    $d = New-JobFolder '20260101000000-abcdef' 'The Cycle (2026)'
    if ($d -ne (Join-Path $mine 'Kodi Shared Library\The Cycle (2026) - abcdef')) { Write-Host "FAIL folder in chosen place: $d"; $script:fail++ }
    $made = New-ManualFolder $mine 'Films'
    $view = Get-ManualFolders $mine
    if (@($view.dirs | Where-Object { $_.name -eq 'Films' }).Count -ne 1 -or $view.path -ne $mine -or -not @($view.shortcuts | Where-Object { $_.name -eq 'Current choice' }).Count) { Write-Host "FAIL folder picker: $($view | ConvertTo-Json -Compress -Depth 4)"; $script:fail++ }
    $threw = $false; try { New-ManualFolder $mine 'a:b' | Out-Null } catch { $threw = $true }
    if (-not $threw) { Write-Host 'FAIL bad folder name accepted'; $script:fail++ }
    if (-not @((Get-ManualFolders '').dirs).Count) { Write-Host 'FAIL no disks listed'; $script:fail++ }
    Set-ManualFolder '' | Out-Null
    if ((Get-MdRoot) -ne $script:MdRoot) { Write-Host 'FAIL back to default folder'; $script:fail++ }

    # two torrents for the same movie: each follows its own queue entry, and a removal deletes only its own
    Remove-Item -LiteralPath $script:MdJobsFile -Force
    $script:queue = @([pscustomobject]@{ id = 11; downloadId = 'AAA'; movieId = 9; title = 'Bugonia.2025.1080p.WEB-DL'; size = 1000; sizeleft = 250; status = 'downloading'; trackedDownloadStatus = 'ok'; timeleft = '00:10:00' },
                      [pscustomobject]@{ id = 12; downloadId = 'BBB'; movieId = 9; title = 'Bugonia.2025.2160p.WEB-DL'; size = 2000; sizeleft = 2000; status = 'warning'; trackedDownloadStatus = 'warning'; statusMessages = @([pscustomobject]@{ title = 'x'; messages = @('No files found are eligible for import') }) })
    $script:deleted = @()
    function Invoke-Arr([string]$Service, [string]$Path, [string]$Method = 'GET', $Body = $null, [int]$TimeoutSec = 8) {
        switch -Regex ($Path) {
            '^/api/v3/movie/lookup' { return [pscustomobject]@{ id = 9; title = 'Bugonia'; year = 2025; tmdbId = 88; images = @() } }
            '^/api/v3/movie/9$' { return [pscustomobject]@{ id = 9; hasFile = $false } }
            '^/api/v3/release/push' { return [pscustomobject]@{ rejected = $false } }
            '^/api/v3/queue\?' { return [pscustomobject]@{ records = $script:queue } }
            '^/api/v3/queue/(\d+)' { $script:deleted += [int]$Matches[1]; return $null }
            default { return $null }
        }
    }
    foreach ($qual in '2160p WEB-DL', '1080p WEB-DL') {
        Add-ManualDownload ([pscustomobject]@{ links = "magnet:?xt=urn:btih:$($qual -replace ' ')"; target = [pscustomobject]@{ kind = 'movie'; id = 9; title = 'Bugonia'; year = 2025; ext = 88 }; quality = $qual }) | Out-Null
    }
    $list = Get-ManualDownloads; $jobs = @(Get-ManualJobList)
    $a = $jobs | Where-Object { $_.rel -eq 'Bugonia.2025.1080p.WEB-DL' }; $b = $jobs | Where-Object { $_.rel -eq 'Bugonia.2025.2160p.WEB-DL' }
    if ($a.dl_id -ne 'AAA' -or $a.pct -ne '75' -or $a.problem -or $b.dl_id -ne 'BBB' -or $b.problem -ne '1' -or $b.message -notmatch 'No files found') { Write-Host "FAIL queue tracking: $($a.dl_id) $($a.pct) $($b.dl_id) $($b.problem) $($b.message)"; $script:fail++ }
    $msg = Remove-ManualDownload $b.id
    if ("$script:deleted" -ne '12' -or $msg -notlike "Removed here and from Radarr's queue*") { Write-Host "FAIL torrent removal: $script:deleted $msg"; $script:fail++ }
    $script:queue = @()                                     # removed in Radarr (or the torrent client)
    $list = Get-ManualDownloads
    if (@($list.jobs).Count) { Write-Host 'FAIL torrent removed in Radarr still listed'; $script:fail++ }
    Remove-Item -LiteralPath $mdTmp -Recurse -Force
}
Write-Host 'checked downloads added by hand'
# The PC agent runs from C:\ProgramData\KodiSharedLibrary: every script it loads must be copied there by the setup.
$installer = Get-Content (Join-Path $repo 'pc\Install-KodiSharedServer.ps1') -Raw
$copied = @(if ($installer -match 'foreach \(\$f in ([^)]+)\) \{\s+Copy-Item') { [regex]::Matches($Matches[1], "'([^']+)'") | ForEach-Object { $_.Groups[1].Value } })
foreach ($agentScript in 'Sync-KodiBackups.ps1', 'Backup-KodiDatabase.ps1', 'Restore-KodiDatabase.ps1') {
    $text = Get-Content (Join-Path $repo "pc\$agentScript") -Raw
    foreach ($m in [regex]::Matches($text, "'([A-Za-z-]+\.ps1)'")) {
        if ($copied -notcontains $m.Groups[1].Value) { Write-Host "FAIL $agentScript loads $($m.Groups[1].Value), which the setup does not copy next to it"; $fail++ }
    }
}
if (-not $copied) { Write-Host 'FAIL could not read the list of scripts the setup copies'; $fail++ }
# MariaDB encryption is off (it made Kodi's library lists slow): the server tuning and the PC's client files say so.
if ($installer -notmatch '''skip-ssl''\s*=\s*\$null') { Write-Host 'FAIL the setup does not turn off MariaDB encryption'; $fail++ }
if ($installer -notmatch '''query_cache_type''\s*=\s*''1''' -or $installer -notmatch '''query_cache_size''\s*=\s*''64M''') { Write-Host 'FAIL the setup does not turn on the MariaDB query cache'; $fail++ }
$cnfFile = Join-Path $tmp 'client-test.cnf'
Write-ClientCnf $cnfFile 'u' 'p' 3306
if ((Get-Content $cnfFile) -notcontains 'skip-ssl') { Write-Host 'FAIL client files do not say skip-ssl'; $fail++ }
Remove-Item $tmp -Recurse -Force
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL OK' }
