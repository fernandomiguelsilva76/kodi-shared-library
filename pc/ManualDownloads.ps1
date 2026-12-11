# Downloads added by hand in the PC dashboard (Downloads > Add a download), for what Radarr/Sonarr's indexers do
# not find. Three ways, chosen from the link:
#   torrent  magnet or .torrent link: pushed to Radarr/Sonarr ("release push"), which send it to THEIR download
#            client and import it as usual. No client settings are needed here.
#   video    a page of a video site (RTP Play and the other sites yt-dlp knows): downloaded on this PC by yt-dlp.
#   files    file hosts (Rapidgator, Nitroflare, ...): handed to JDownloader 2 through its Folder Watch folder,
#            which downloads (with the user's accounts) and extracts the parts.
# Video and files land in a folder of their own under downloads\, then Radarr/Sonarr import it
# (DownloadedMoviesScan / DownloadedEpisodesScan, move), so they rename and file it like any other download.
# Windows PowerShell 5.1, ASCII only.

$script:MdRoot = Join-Path $script:KslRoot 'downloads'
$script:MdTools = Join-Path $script:KslRoot 'tools'
$script:MdLogs = Join-Path $script:KslRoot 'manual-logs'     # yt-dlp's output, never in the user's folder
$script:MdJobsFile = Join-Path $script:KslRoot 'manual-downloads.json'
$script:MdVideoExt = '\.(mkv|mp4|m4v|avi|ts|webm|mov|wmv)$'
# File hosts handled by JDownloader (any other http link is tried as a video page with yt-dlp).
$script:MdFileHosts = 'rapidgator\.net|rg\.to|nitroflare\.com|nitro\.download|1fichier\.com|uploaded\.net|ul\.to|turbobit\.net|katfile\.com|ddownload\.com|mega\.nz|mediafire\.com|uptobox\.com|filefactory\.com|hitfile\.net|fikper\.com|clicknupload\.\w+|send\.cm|usersdrive\.com|dropapk\.to|drop\.download|pixeldrain\.com|gofile\.io|krakenfiles\.com|filestore\.me'

function Get-ManualLinkKind([string[]]$Links) {
    $l = @($Links | Where-Object { $_ })
    if (-not $l) { throw 'Paste a link.' }
    foreach ($u in $l) {
        if ($u -match '[\s"''<>`]') { throw "Not a valid link: $u" }
        if ($u -notmatch '^(magnet:\?|https?://)') { throw "Only magnet and http(s) links: $u" }
    }
    if ($l[0] -match '^magnet:\?' -or ($l.Count -eq 1 -and $l[0] -match '\.torrent($|\?)')) {
        if ($l.Count -gt 1) { throw 'One torrent at a time.' }
        return 'torrent'
    }
    if (@($l | Where-Object { $_ -match "^https?://([^/]+\.)?($script:MdFileHosts)(/|$)" }).Count -eq $l.Count) { return 'files' }
    if ($l.Count -gt 1) { throw 'Several links only for file hosts (the parts of one download).' }
    return 'video'
}

# ---- jobs file ----------------------------------------------------------------------------------------------------
function Get-ManualJobList {
    if (-not (Test-Path -LiteralPath $script:MdJobsFile)) { return @() }
    try { $list = @((Get-Content -LiteralPath $script:MdJobsFile -Raw -Encoding UTF8 | ConvertFrom-Json) | Where-Object { $_ }) } catch { return @() }
    # Fields added after the first version, so older entries can be updated too.
    foreach ($j in $list) { foreach ($f in 'rel', 'dl_id', 'seen', 'problem') { if (-not $j.PSObject.Properties[$f]) { $j | Add-Member -NotePropertyName $f -NotePropertyValue '' } } }
    return $list
}
function Save-ManualJobList($Jobs) {
    # Finished ones are kept 7 days.
    $keep = @($Jobs | Where-Object { $_ -and ($_.state -notin @('done', 'failed', 'rejected') -or ((Get-Date) - [datetime]$_.finished).TotalDays -lt 7) })
    $json = ConvertTo-Json -InputObject @($keep) -Depth 4
    [IO.File]::WriteAllText($script:MdJobsFile, $json, $script:Utf8NoBom)
}

# ---- Radarr / Sonarr -----------------------------------------------------------------------------------------------
function ConvertTo-PlainTitle([string]$Text) {
    # Without accents or symbols, for file and release names Radarr/Sonarr parse ("Ruido" for "Ruido").
    $n = $Text.Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object Text.StringBuilder
    foreach ($ch in $n.ToCharArray()) { if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne 'NonSpacingMark') { [void]$sb.Append($ch) } }
    return (($sb.ToString() -replace "[^A-Za-z0-9' ]", ' ') -replace "'", '' -replace '\s+', ' ').Trim()
}

function Find-ManualTarget([string]$Kind, [string]$Term) {
    if ($Term.Trim().Length -lt 2) { return @() }
    $t = [uri]::EscapeDataString($Term.Trim())
    $svc = if ($Kind -eq 'movie') { 'radarr' } else { 'sonarr' }
    if (-not (Get-DashConfig).$svc.url) { throw "Connect $(if ($svc -eq 'radarr') { 'Radarr' } else { 'Sonarr' }) in Settings first." }
    $path = if ($Kind -eq 'movie') { "/api/v3/movie/lookup?term=$t" } else { "/api/v3/series/lookup?term=$t" }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($m in @(Invoke-Arr $svc $path -TimeoutSec 20 | Select-Object -First 12)) {
        $out.Add([pscustomobject]@{
            kind = $Kind; id = [int]$m.id; title = "$($m.title)"; year = [int]$m.year
            ext = $(if ($Kind -eq 'movie') { [int]$m.tmdbId } else { [int]$m.tvdbId })
            poster = (Get-ArrPoster $m.images); in_arr = ([int]$m.id -gt 0) })
    }
    return $out.ToArray()
}

function Get-ArrDefaults([string]$Svc) {
    $root = @(Invoke-Arr $Svc '/api/v3/rootfolder') | Select-Object -First 1
    $prof = @(Invoke-Arr $Svc '/api/v3/qualityprofile') | Select-Object -First 1
    if (-not $root -or -not $prof) { throw "$Svc has no root folder or quality profile yet." }
    return @{ root = "$($root.path)"; profile = [int]$prof.id }
}

# Makes sure Radarr/Sonarr have the movie or series (added monitored, without searching) and that the movie or the
# episode is monitored. Returns @{ id; episodeId; label; title; year }.
function Initialize-ManualTarget($T, [int]$Season, [int]$Episode) {
    if ($T.kind -eq 'movie') {
        $id = [int]$T.id
        if ($id -le 0) {
            $d = Get-ArrDefaults 'radarr'
            $m = Invoke-Arr 'radarr' '/api/v3/movie' 'POST' @{ title = "$($T.title)"; tmdbId = [int]$T.ext; year = [int]$T.year
                qualityProfileId = $d.profile; rootFolderPath = $d.root; monitored = $true; minimumAvailability = 'released'
                addOptions = @{ searchForMovie = $false } } -TimeoutSec 30
            $id = [int]$m.id
        } else {
            Invoke-Arr 'radarr' '/api/v3/movie/editor' 'PUT' @{ movieIds = @($id); monitored = $true } | Out-Null
        }
        return @{ id = $id; episodeId = 0; label = "$($T.title) ($($T.year))"; title = "$($T.title)"; year = [int]$T.year }
    }
    if ($Season -lt 0 -or $Episode -lt 1) { throw 'Choose the season and episode.' }
    $id = [int]$T.id
    if ($id -le 0) {
        $d = Get-ArrDefaults 'sonarr'
        $s = Invoke-Arr 'sonarr' '/api/v3/series' 'POST' @{ title = "$($T.title)"; tvdbId = [int]$T.ext; year = [int]$T.year
            qualityProfileId = $d.profile; rootFolderPath = $d.root; seasonFolder = $true; monitored = $true; seriesType = 'standard'
            addOptions = @{ monitor = 'none'; searchForMissingEpisodes = $false } } -TimeoutSec 30
        $id = [int]$s.id
    }
    $ep = $null
    for ($i = 0; $i -lt 10 -and -not $ep; $i++) {     # a series just added gets its episodes a few seconds later
        $ep = @(Invoke-Arr 'sonarr' "/api/v3/episode?seriesId=$id&seasonNumber=$Season") | Where-Object { [int]$_.episodeNumber -eq $Episode } | Select-Object -First 1
        if (-not $ep) { Start-Sleep -Seconds 2 }
    }
    if (-not $ep) { throw ('Sonarr does not know S{0:D2}E{1:D2} of {2}.' -f $Season, $Episode, $T.title) }
    Invoke-Arr 'sonarr' '/api/v3/episode/monitor' 'PUT' @{ episodeIds = @([int]$ep.id); monitored = $true } | Out-Null
    return @{ id = $id; episodeId = [int]$ep.id; title = "$($T.title)"; year = [int]$T.year
              label = ('{0} S{1:D2}E{2:D2}' -f $T.title, $Season, $Episode) + $(if ($ep.title) { " - $($ep.title)" } else { '' }) }
}

# ---- tools ---------------------------------------------------------------------------------------------------------
function Get-YtDlp {
    $exe = Join-Path $script:MdTools 'yt-dlp.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        # From the fixed address of yt-dlp's own releases, checked against the SHA-256 list published with it.
        if (-not (Test-Path $script:MdTools)) { New-Item -ItemType Directory -Path $script:MdTools | Out-Null }
        $base = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $tmp = "$exe.download"
        Invoke-WebRequest -Uri ($base + 'yt-dlp.exe') -OutFile $tmp -UseBasicParsing -TimeoutSec 300
        $sums = (Invoke-WebRequest -Uri ($base + 'SHA2-256SUMS') -UseBasicParsing -TimeoutSec 60).Content
        if ($sums -is [byte[]]) { $sums = [Text.Encoding]::ASCII.GetString($sums) }
        $want = ([regex]::Match($sums, '(?m)^([0-9a-fA-F]{64})\s+\*?yt-dlp\.exe\s*$')).Groups[1].Value
        $got = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
        if (-not $want -or $want -ne $got) { Remove-Item -LiteralPath $tmp -Force; throw 'yt-dlp download did not match its published checksum.' }
        Move-Item -LiteralPath $tmp -Destination $exe -Force
        Set-Content -LiteralPath (Join-Path $script:MdTools 'yt-dlp.updated') -Value (Get-Date -Format o)
    } else {
        # Video sites change often: yt-dlp updates itself once a day.
        $stamp = Join-Path $script:MdTools 'yt-dlp.updated'
        $last = if (Test-Path $stamp) { (Get-Item $stamp).LastWriteTime } else { [datetime]::MinValue }
        if (((Get-Date) - $last).TotalHours -ge 24) {
            try { & $exe -U 2>&1 | Out-Null } catch { }
            Set-Content -LiteralPath $stamp -Value (Get-Date -Format o)
        }
    }
    return $exe
}

function Get-FfmpegDir {
    $local = Join-Path $script:MdTools 'ffmpeg.exe'
    if (Test-Path -LiteralPath $local) { return $script:MdTools }
    $cmd = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
    if ($cmd) { return (Split-Path $cmd.Source) }
    return $null
}

# JDownloader 2: its folder (where JDownloader.jar is) and its Folder Watch folder.
function Get-JDownloader {
    $cands = @((Join-Path $env:LOCALAPPDATA 'JDownloader 2.0'), (Join-Path $env:LOCALAPPDATA 'JDownloader 2'),
               (Join-Path $env:ProgramFiles 'JDownloader'), (Join-Path ${env:ProgramFiles(x86)} 'JDownloader'),
               (Join-Path $env:USERPROFILE 'JDownloader 2.0'), 'C:\JDownloader 2.0', 'C:\JDownloader')
    # The PC agent runs as SYSTEM: look in each user's folder too.
    $cands += @(Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'AppData\Local\JDownloader 2.0' })
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'JDownloader.jar'))) {
            # Folder Watch is on when its settings file says so (the folder alone proves nothing: this app creates it).
            $fw = Join-Path $c 'folderwatch'
            $on = $false
            $cfgFile = Join-Path $c 'cfg\org.jdownloader.extensions.folderwatchV2.FolderWatchExtension.json'
            if (Test-Path -LiteralPath $cfgFile) { try { $on = [bool]((Get-Content -LiteralPath $cfgFile -Raw | ConvertFrom-Json).enabled) } catch { } }
            # Its local API (Settings > Advanced Settings > RemoteAPI: deprecatedapienabled, this PC only) lets the
            # list show JDownloader's own status and errors, and keeps removals in step both ways.
            $port = 0
            $apiFile = Join-Path $c 'cfg\org.jdownloader.api.RemoteAPIConfig.json'
            if (Test-Path -LiteralPath $apiFile) {
                try { $a = Get-Content -LiteralPath $apiFile -Raw | ConvertFrom-Json
                      if ($a.deprecatedapienabled) { $port = $(if ($a.deprecatedapiport) { [int]$a.deprecatedapiport } else { 3128 }) } } catch { }
            }
            return @{ dir = $c; watch = $fw; watching = $on; api = $port }
        }
    }
    return $null
}

# Where downloads added by hand go: a "Kodi Shared Library" folder inside the folder chosen in the dashboard
# (dashboard.json, manual_dir), else the default. Each download gets its own subfolder there, named after the title,
# so the app knows when it is complete and tells Radarr/Sonarr exactly what to import.
function Get-MdRoot {
    $c = Get-DashConfig
    if ($c -and $c.PSObject.Properties['manual_dir'] -and "$($c.manual_dir)") { return (Join-Path "$($c.manual_dir)" 'Kodi Shared Library') }
    return $script:MdRoot
}

function Grant-MdAccess([string]$Dir) {
    # Radarr/Sonarr (often a service account) must be able to read and move the files out of here.
    & icacls.exe $Dir /grant '*S-1-5-32-545:(OI)(CI)M' /grant '*S-1-5-18:(OI)(CI)F' 2>&1 | Out-Null
}

function Set-ManualFolder([string]$Path) {
    $p = "$Path".Trim().Trim('"').TrimEnd('\')
    if (-not $p) {
        $c = Get-DashConfig; Set-Prop $c 'manual_dir' ''; Save-DashConfig $c
        return "Downloads added by hand go to $($script:MdRoot) again."
    }
    # A folder on a disk of this PC: the PC agent (SYSTEM) and Radarr/Sonarr cannot rely on mapped network drives.
    if ($p -match '^[A-Za-z]:$') { $p += '\' }
    if ($p -notmatch '^[A-Za-z]:\\[^<>"|?*]*$') { throw 'Use a folder on a disk of this PC, like D:\Downloads (not a network or relative path).' }
    if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force -ErrorAction Stop | Out-Null }
    $probe = Join-Path $p ('.ksl-write-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    try { [IO.File]::WriteAllText($probe, 'x'); Remove-Item -LiteralPath $probe -Force } catch { throw "Cannot write in $p." }
    $full = (Resolve-Path -LiteralPath $p).ProviderPath
    $c = Get-DashConfig; Set-Prop $c 'manual_dir' $full; Save-DashConfig $c
    return "New downloads added by hand go to $(Join-Path $full 'Kodi Shared Library'), each in its own folder. Ones already started stay where they are."
}

# Folder picker for Change folder: the fixed disks, or the folders inside one folder, plus shortcuts (JDownloader's
# download folder, the user's Downloads, the current choice). Only folders on this PC's disks.
function Test-LocalFolderPath([string]$P) { return [bool]($P -match '^[A-Za-z]:\\[^<>"|?*]*$') }

function Get-ManualFolders([string]$Path) {
    $short = @()
    $jd = Get-JDownloader
    if ($jd) {
        $g = Join-Path $jd.dir 'cfg\org.jdownloader.settings.GeneralSettings.json'
        if (Test-Path -LiteralPath $g) { try { $f = "$((Get-Content -LiteralPath $g -Raw | ConvertFrom-Json).defaultdownloadfolder)"; if ((Test-LocalFolderPath $f) -and (Test-Path -LiteralPath $f)) { $short += [ordered]@{ name = "JDownloader's download folder"; path = $f } } } catch { } }
    }
    $dl = Join-Path $env:USERPROFILE 'Downloads'
    if ((Test-LocalFolderPath $dl) -and (Test-Path -LiteralPath $dl)) { $short += [ordered]@{ name = 'Downloads'; path = $dl } }
    $c = Get-DashConfig
    if ($c -and $c.PSObject.Properties['manual_dir'] -and "$($c.manual_dir)") { $short += [ordered]@{ name = 'Current choice'; path = "$($c.manual_dir)" } }

    $p = "$Path".Trim()
    if (-not $p) {
        $drives = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } | ForEach-Object {
            [ordered]@{ name = ('{0} {1}({2:N0} GB free)' -f $_.Name.TrimEnd('\'), $(if ($_.VolumeLabel) { "$($_.VolumeLabel) " } else { '' }), ($_.AvailableFreeSpace / 1GB)); path = $_.Name } })
        return [ordered]@{ path = ''; parent = $null; dirs = $drives; shortcuts = $short }
    }
    if ($p -match '^[A-Za-z]:$') { $p += '\' }
    if (-not (Test-LocalFolderPath $p) -or -not (Test-Path -LiteralPath $p -PathType Container)) { throw 'That folder is not on a disk of this PC.' }
    $full = (Resolve-Path -LiteralPath $p).ProviderPath
    $dirs = @(Get-ChildItem -LiteralPath $full -Directory -Force -ErrorAction SilentlyContinue |
              Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::Hidden) -and -not ($_.Attributes -band [IO.FileAttributes]::System) } |
              Sort-Object Name | Select-Object -First 500 | ForEach-Object { [ordered]@{ name = $_.Name; path = $_.FullName } })
    $parent = Split-Path $full -Parent
    $drive = New-Object IO.DriveInfo ($full.Substring(0, 1))
    return [ordered]@{ path = $full; parent = $(if ($parent) { $parent } else { '' }); dirs = $dirs; shortcuts = $short; free_gb = [math]::Round($drive.AvailableFreeSpace / 1GB) }
}

function New-ManualFolder([string]$Path, [string]$Name) {
    $n = "$Name".Trim()
    if (-not $n -or $n -match '[\\/:*?"<>|]' -or $n -in @('.', '..')) { throw 'Not a valid folder name.' }
    if (-not (Test-LocalFolderPath $Path) -or -not (Test-Path -LiteralPath $Path -PathType Container)) { throw 'That folder is not on a disk of this PC.' }
    $new = Join-Path $Path $n
    New-Item -ItemType Directory -Path $new -Force -ErrorAction Stop | Out-Null
    return $new
}

function Get-DemoManualFolders([string]$Path) {
    $short = @([ordered]@{ name = "JDownloader's download folder"; path = 'D:\Downloads' }, [ordered]@{ name = 'Downloads'; path = 'C:\Users\you\Downloads' })
    if (-not $Path) { return [ordered]@{ path = ''; parent = $null; dirs = @([ordered]@{ name = 'C: Windows (120 GB free)'; path = 'C:\' }, [ordered]@{ name = 'D: Data (1,830 GB free)'; path = 'D:\' }); shortcuts = $short } }
    $base = $Path.TrimEnd('\')
    return [ordered]@{ path = $Path; parent = $(if ($base.Length -le 2) { '' } else { Split-Path $Path -Parent }); free_gb = 1830; shortcuts = $short
                       dirs = @('Downloads', 'Movies', 'TV Shows') | ForEach-Object { [ordered]@{ name = $_; path = "$base\$_" } } }
}

function New-JobFolder([string]$Id, [string]$Name = '') {
    $root = Get-MdRoot
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null; Grant-MdAccess $root }
    $leaf = if ($Name) { ($Name -replace '[\\/:*?"<>|]', '' -replace '\s+', ' ').Trim() + ' - ' + $Id.Substring($Id.Length - 6) } else { $Id }   # no [ ]: PowerShell reads them as wildcards
    $dir = Join-Path $root $leaf
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function Format-Arg([string]$a) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }

# ---- add -----------------------------------------------------------------------------------------------------------
function Add-ManualDownload($Body) {
    $links = @("$($Body.links)" -split "[\r\n]+" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $how = Get-ManualLinkKind $links
    $kind = if ($Body.target.kind -eq 'movie') { 'movie' } else { 'episode' }
    $svc = if ($kind -eq 'movie') { 'radarr' } else { 'sonarr' }
    $T = [pscustomobject]@{ kind = $(if ($kind -eq 'movie') { 'movie' } else { 'series' }); id = [int]$Body.target.id; title = "$($Body.target.title)"
                            year = [int]$Body.target.year; ext = [int]$Body.target.ext }
    if (-not $T.title -or $T.ext -le 0) { throw 'Choose the movie or TV show it is.' }
    $season = [int]$Body.season; $episode = [int]$Body.episode
    $tgt = Initialize-ManualTarget $T $season $episode
    $id = (Get-Date -Format 'yyyyMMddHHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 6))
    $plain = ConvertTo-PlainTitle $tgt.title
    $job = [ordered]@{ id = $id; how = $how; kind = $kind; svc = $svc; arr_id = $tgt.id; episode_id = $tgt.episodeId; label = $tgt.label
                       link = $links[0]; parts = $links.Count; state = 'downloading'; message = ''; added = (Get-Date -Format 's'); finished = ''
                       rel = ''; dl_id = ''; seen = ''; problem = ''
                       dir = ''; crawl = ''; pid = 0; pstart = ''; cmd_id = 0; pct = ''; eta = ''; bytes = 0; stable = '' }

    if ($how -eq 'torrent') {
        $quality = "$($Body.quality)"; if ($quality -notmatch '^[A-Za-z0-9 .-]{2,30}$') { $quality = '1080p WEB-DL' }
        $name = if ($kind -eq 'movie') { "$plain $($tgt.year) $quality" } else { '{0} S{1:D2}E{2:D2} {3}' -f $plain, $season, $episode, $quality }
        $job.rel = $name -replace ' ', '.'
        $rel = @{ title = $job.rel; downloadUrl = $links[0]; protocol = 'torrent'; publishDate = (Get-Date).ToUniversalTime().ToString('s') + 'Z' }
        if ($links[0] -like 'magnet:*') { $rel.magnetUrl = $links[0] }
        if ($kind -eq 'movie') { $rel.tmdbId = [int]$T.ext; $rel.movieId = $tgt.id } else { $rel.tvdbId = [int]$T.ext; $rel.seriesId = $tgt.id; $rel.episodeIds = @($tgt.episodeId) }
        $res = @(Invoke-Arr $svc '/api/v3/release/push' 'POST' $rel -TimeoutSec 60) | Select-Object -First 1
        $why = @($res.rejections | ForEach-Object { if ($_.reason) { $_.reason } else { "$_" } }) -join '; '
        if ($res -and ($res.rejected -or $res.downloadAllowed -eq $false) -and $why) {
            $job.state = 'rejected'; $job.message = "$(if ($svc -eq 'radarr') { 'Radarr' } else { 'Sonarr' }) refused it: $why"; $job.finished = (Get-Date -Format 's')
        } else {
            $job.state = 'sent'; $job.message = "Sent to $(if ($svc -eq 'radarr') { "Radarr's" } else { "Sonarr's" }) download client; it shows in its queue below"
        }
    } elseif ($how -eq 'video') {
        $exe = Get-YtDlp
        if (-not (Test-Path -LiteralPath $script:MdLogs)) { New-Item -ItemType Directory -Path $script:MdLogs | Out-Null }
        $dir = New-JobFolder $id $tgt.label
        $name = if ($kind -eq 'movie') { "$plain ($($tgt.year)) WEBDL-%(height)sp.%(ext)s" } else { '{0} - S{1:D2}E{2:D2} - WEBDL-%(height)sp.%(ext)s' -f $plain, $season, $episode }
        $ff = Get-FfmpegDir
        $ytArgs = @('--newline', '--no-playlist', '--no-mtime', '-o', (Join-Path $dir $name))
        if ($ff) { $ytArgs += @('--ffmpeg-location', $ff, '-f', 'bv*+ba/b', '--merge-output-format', 'mkv') } else { $ytArgs += @('-f', 'b') }
        $ytArgs += @('--', $links[0])
        $p = Start-Process -FilePath $exe -ArgumentList (($ytArgs | ForEach-Object { Format-Arg $_ }) -join ' ') -WindowStyle Hidden -PassThru `
                           -RedirectStandardOutput (Join-Path $script:MdLogs "$id.log") -RedirectStandardError (Join-Path $script:MdLogs "$id.err")
        $job.dir = $dir; $job.pid = $p.Id; $job.pstart = $p.StartTime.ToString('o')
        $job.message = 'yt-dlp is starting'
    } else {
        $jd = Get-JDownloader
        if (-not $jd) { throw 'JDownloader 2 was not found on this PC. Install it from jdownloader.org (and its Folder Watch extension), then try again.' }
        if (-not (Test-Path -LiteralPath $jd.watch)) { New-Item -ItemType Directory -Path $jd.watch | Out-Null }
        $dir = New-JobFolder $id $tgt.label
        $crawl = @([ordered]@{ text = ($links -join "`n"); packageName = "KSL $id $plain"; downloadFolder = $dir; autoStart = 'TRUE'
                               autoConfirm = 'TRUE'; extractAfterDownload = 'TRUE'; forcedStart = 'TRUE'; enabled = 'TRUE'; overwritePackagizerEnabled = $true })
        $job.crawl = Join-Path $jd.watch "ksl-$id.crawljob"
        [IO.File]::WriteAllText($job.crawl, (ConvertTo-Json -InputObject $crawl -Depth 3), $script:Utf8NoBom)
        $job.dir = $dir
        $job.message = $(if ($jd.watching) { 'Handed to JDownloader' } else { 'Handed to JDownloader: turn on its Folder Watch extension (Settings > Extension Modules) if nothing starts' })
    }
    $all = @(Get-ManualJobList) + @([pscustomobject]$job)
    Save-ManualJobList $all
    if (Get-Command Write-DashLog -ErrorAction SilentlyContinue) { Write-DashLog "manual download added: $how $($tgt.label)" }
    return $(if ($job.state -eq 'rejected') { $job.message } else { "$($tgt.label): $($job.message)." })
}

# ---- follow up -----------------------------------------------------------------------------------------------------
function Test-JobProcess($J) {
    if (-not $J.pid) { return $false }
    $p = Get-Process -Id ([int]$J.pid) -ErrorAction SilentlyContinue
    return [bool]($p -and $J.pstart -and ([math]::Abs(($p.StartTime - [datetime]$J.pstart).TotalSeconds) -lt 2))
}

function Get-JobVideos([string]$Dir) {
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $script:MdVideoExt -and $_.Name -notmatch '\.part$|\.ytdl$' })
}

function Complete-Job($J, [string]$State, [string]$Message) {
    $J.state = $State; $J.message = $Message; $J.finished = (Get-Date -Format 's'); $J.pct = ''; $J.eta = ''
    if ($State -eq 'done' -and $J.dir -and (Test-Path -LiteralPath $J.dir)) { Remove-Item -LiteralPath $J.dir -Recurse -Force -ErrorAction SilentlyContinue }
    foreach ($f in "$($J.id).log", "$($J.id).err") { Remove-Item -LiteralPath (Join-Path $script:MdLogs $f) -Force -ErrorAction SilentlyContinue }
}

function Start-JobImport($J) {
    $name = if ($J.svc -eq 'radarr') { 'DownloadedMoviesScan' } else { 'DownloadedEpisodesScan' }
    $c = Invoke-Arr $J.svc '/api/v3/command' 'POST' @{ name = $name; path = $J.dir; importMode = 'Move' }
    $J.cmd_id = [int]$c.id; $J.state = 'importing'; $J.pct = ''; $J.eta = ''
    $J.message = "$(if ($J.svc -eq 'radarr') { 'Radarr' } else { 'Sonarr' }) is importing it"
}

# yt-dlp's error in plain words. A video protected with DRM (only the site's own players may show it; RTP Play does
# this for its series) cannot be downloaded: yt-dlp says "DRM", or for some sites only "No video formats found".
function Get-YtDlpFailure([string]$Why, [string]$Link) {
    $w = ($Why -replace '^ERROR:\s*', '' -replace ';\s*please report this issue.*$', '').Trim()
    if ($w -match 'DRM' -or ($w -match 'No video formats found' -and $Link -match '^https?://([^/]+\.)?rtp\.pt/')) {
        return 'The site protects this video (DRM), so it cannot be downloaded: watch it on the site or its app.'
    }
    if (-not $w) { return 'yt-dlp stopped without a video' }
    return "yt-dlp: $w"
}

# ---- JDownloader's local API ---------------------------------------------------------------------------------------
# Each parameter goes as JSON, in order, after the "?" (JDownloader's "deprecated" local API, 127.0.0.1 only).
function Invoke-JdApi([int]$Port, [string]$Path, [object[]]$Params = @()) {
    # Lists of ids are written by hand: Windows PowerShell 5.1 turns a wrapped array into {"value":...,"Count":...}.
    $parts = foreach ($p in $Params) {
        $json = if ($p -is [System.Array]) { '[' + ((@($p) | ForEach-Object { ([long]$_).ToString([Globalization.CultureInfo]::InvariantCulture) }) -join ',') + ']' } else { ConvertTo-Json -InputObject $p -Compress -Depth 4 }
        [uri]::EscapeDataString($json)
    }
    $q = @($parts) -join '&'
    $r = Invoke-RestMethod -Uri ("http://127.0.0.1:$Port/$Path" + $(if ($q) { "?$q" } else { '' })) -TimeoutSec 5
    if ($r -and $r.PSObject.Properties['data']) { $r = $r.data }
    if ($r -is [System.Array]) { foreach ($x in $r) { $x } } elseif ($null -ne $r) { $r }
}

# This job's packages in JDownloader (named "KSL <job id> ...", so two downloads of the same title never mix), in
# Downloads or still in the LinkGrabber. $null when the API is off or JDownloader is closed.
function Get-JdJob($J) {
    $jd = Get-JDownloader
    if (-not $jd -or -not $jd.api) { return $null }
    try {
        $mine = "KSL $($J.id) *"
        $pk = @(Invoke-JdApi $jd.api 'downloadsV2/queryPackages' @(@{ saveTo = $true; childCount = $true }) | Where-Object { "$($_.name)" -like $mine })
        if ($pk) {
            $links = @(Invoke-JdApi $jd.api 'downloadsV2/queryLinks' @(@{ packageUUIDs = @($pk | ForEach-Object { [long]$_.uuid }); status = $true; finished = $true; running = $true
                                                                          bytesLoaded = $true; bytesTotal = $true; enabled = $true; skipped = $true; eta = $true; extractionStatus = $true }))
            return @{ where = 'downloads'; packages = $pk; links = $links; port = $jd.api }
        }
        $lg = @(Invoke-JdApi $jd.api 'linkgrabberv2/queryPackages' @(@{ saveTo = $true; childCount = $true }) | Where-Object { "$($_.name)" -like $mine })
        if ($lg) { return @{ where = 'linkgrabber'; packages = $lg; links = @(); port = $jd.api } }
        return @{ where = 'none'; packages = @(); links = @(); port = $jd.api }
    } catch { return $null }
}

# A link JDownloader has given up on (file gone, blocked, host problem, skipped), as opposed to waiting or working.
function Test-JdLinkProblem($L) {
    if ($L.finished -or $L.running) { return $false }
    if ($L.skipped) { return $true }
    $s = "$($L.status)".Trim()
    # "Temporarily unavailable", "limit reached", ... : JDownloader tries again by itself after a while.
    return [bool]($s -and $s -notmatch '^(wait|queued|connecting|download|starting|extract|finished|merg|moving|check|hash|crc|verif|unpack|ok\b)' -and $s -notmatch 'temporar|retry|try again|limit|reconnect')
}

function Format-Eta([double]$Seconds) {
    if ($Seconds -le 0) { return '' }
    $t = [timespan]::FromSeconds($Seconds)
    return $(if ($t.TotalHours -ge 1) { '{0}:{1:D2}:{2:D2}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds } else { '{0:D2}:{1:D2}' -f $t.Minutes, $t.Seconds })
}

# ---- Radarr / Sonarr queue -----------------------------------------------------------------------------------------
# The queue entry of a pushed torrent. Once found, its download id is kept, so a second download of the same movie or
# episode (another link added by hand, or one Radarr/Sonarr found) is never taken for this one. The first time, the
# release name pushed decides; failing that, an entry for the same movie/episode that no other job has claimed.
function Find-ArrQueueItem($J, $Others = @()) {
    $extra = if ($J.svc -eq 'radarr') { 'includeUnknownMovieItems=false' } else { 'includeUnknownSeriesItems=false' }
    $q = Invoke-Arr $J.svc "/api/v3/queue?page=1&pageSize=500&$extra"
    $recs = @($q.records)
    if ($J.dl_id) { return ($recs | Where-Object { "$($_.downloadId)" -eq $J.dl_id } | Select-Object -First 1) }
    $taken = @($Others | Where-Object { $_.id -ne $J.id -and $_.dl_id } | ForEach-Object { "$($_.dl_id)" })
    $mine = @($recs | Where-Object { "$($_.downloadId)" -notin $taken -and $(if ($J.svc -eq 'radarr') { [int]$_.movieId -eq [int]$J.arr_id } else { [int]$_.episodeId -eq [int]$J.episode_id }) })
    $byName = $mine | Where-Object { $J.rel -and "$($_.title)" -eq $J.rel } | Select-Object -First 1
    return $(if ($byName) { $byName } else { $mine | Select-Object -First 1 })
}

function Update-ManualJob($J, $All = @()) {
    $who = if ($J.svc -eq 'radarr') { 'Radarr' } else { 'Sonarr' }
    switch ($J.state) {
        'sent' {
            # Torrent: Radarr/Sonarr do the rest; done once the movie or episode has its file.
            $has = if ($J.svc -eq 'radarr') { (Invoke-Arr 'radarr' "/api/v3/movie/$($J.arr_id)").hasFile } else { (Invoke-Arr 'sonarr' "/api/v3/episode/$($J.episode_id)").hasFile }
            if ($has) { Complete-Job $J 'done' "In the library ($who imported it)"; return }
            $qi = Find-ArrQueueItem $J $All
            if ($qi) {
                $J.dl_id = "$($qi.downloadId)"; $J.seen = '1'
                $size = [double]$qi.size; $left = [double]$qi.sizeleft
                $J.pct = $(if ($size -gt 0) { [math]::Round(($size - $left) / $size * 100, 1).ToString([Globalization.CultureInfo]::InvariantCulture) } else { '' })
                $J.eta = "$($qi.timeleft)"
                $why = @(@($qi.statusMessages) | ForEach-Object { @($_.messages) } | Where-Object { $_ }) -join '; '
                if (-not $why) { $why = "$($qi.errorMessage)" }
                if ("$($qi.trackedDownloadStatus)" -in @('warning', 'error') -or "$($qi.status)" -match 'fail|warning') {
                    $J.problem = '1'; $J.message = "${who}: $(if ($why) { $why } else { $qi.status }) (fix it in $who > Activity > Queue, or remove this)"
                } else {
                    $J.problem = ''
                    $J.message = $(if ("$($qi.trackedDownloadState)" -match 'import') { "Downloaded; $who is importing it" }
                                   elseif ($size -gt 0) { "{0}'s download client: {1:N1} of {2:N1} GB ({3})" -f $who, (($size - $left) / 1GB), ($size / 1GB), $qi.status }
                                   else { "{0}'s download client: {1}" -f $who, $qi.status })
                }
                return
            }
            if ($J.seen) { $J.state = 'removed'; return }   # it was in the queue and was removed there (or in the client)
            if (((Get-Date) - [datetime]$J.added).TotalDays -gt 14) { Complete-Job $J 'failed' "Not imported after 14 days: see $who > Activity" }
        }
        'downloading' {
            if ($J.how -eq 'video') {
                $log = Join-Path $script:MdLogs "$($J.id).log"
                $tail = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log -Tail 30 -ErrorAction SilentlyContinue) } else { @() }
                $m = $tail | Select-String -Pattern '\[download\]\s+([\d.]+)%(?:\s+of\s+~?\s*([\d.]+\s*\w+))?(?:.*ETA\s+(\S+))?' | Select-Object -Last 1
                if ($m) { $J.pct = $m.Matches[0].Groups[1].Value; $J.eta = $m.Matches[0].Groups[3].Value; $J.message = "yt-dlp: $($m.Matches[0].Groups[2].Value)".TrimEnd(': ') }
                if (Test-JobProcess $J) { return }
                if (@(Get-JobVideos $J.dir).Count) { Start-JobImport $J; return }
                $err = Join-Path $script:MdLogs "$($J.id).err"
                $why = if (Test-Path -LiteralPath $err) { @(Get-Content -LiteralPath $err -ErrorAction SilentlyContinue | Where-Object { $_ -match 'ERROR' } | Select-Object -Last 1) -join '' } else { '' }
                Complete-Job $J 'failed' (Get-YtDlpFailure $why $J.link)
            } else {
                # JDownloader: done when a video sits in the folder, nothing is still being written and its size
                # has not changed for 2 minutes (the parts are extracted after the download).
                $files = @(Get-ChildItem -LiteralPath $J.dir -Recurse -File -ErrorAction SilentlyContinue)
                $J.bytes = [long](($files | Measure-Object Length -Sum).Sum)
                $busy = @($files | Where-Object { $_.Name -match '\.part$' }).Count
                $vids = @($files | Where-Object { $_.Name -match $script:MdVideoExt })
                $J.message = $(if ($vids) { 'JDownloader: extracting / checking' } else { 'JDownloader: {0:N1} GB so far' -f ($J.bytes / 1GB) })
                $J.problem = ''
                $api = Get-JdJob $J
                if ($api -and $api.where -eq 'linkgrabber') {
                    $J.seen = '1'; $J.message = "Waiting in JDownloader's LinkGrabber: confirm it there (Start all downloads)"
                } elseif ($api -and $api.where -eq 'downloads') {
                    $J.seen = '1'
                    $L = @($api.links); $open = @($L | Where-Object { -not $_.finished })
                    # JDownloader leaves out the fields that have no value (no eta when not downloading, ...).
                    $total = 0.0; $loaded = 0.0; $etaMax = 0.0
                    foreach ($x in $L) { $total += [double]$x.bytesTotal; $loaded += [double]$x.bytesLoaded }
                    foreach ($x in $open) { if ([double]$x.eta -gt $etaMax) { $etaMax = [double]$x.eta } }
                    $bad = @($open | Where-Object { Test-JdLinkProblem $_ })
                    if ($total -gt 0 -and -not $vids) { $J.pct = [math]::Round($loaded / $total * 100, 1).ToString([Globalization.CultureInfo]::InvariantCulture) }
                    $J.eta = Format-Eta $etaMax
                    if ($bad -and $bad.Count -eq $open.Count) {
                        $J.problem = '1'; $J.pct = ''; $J.eta = ''
                        $J.message = "JDownloader: $(@($bad | ForEach-Object { "$($_.status)".Trim() } | Where-Object { $_ } | Select-Object -Unique) -join '; ') (fix it in JDownloader, or remove this)"
                    } elseif (-not $open) {
                        # Archives (.rar/.zip/.7z, in parts or not) are extracted by JDownloader's Archive Extractor
                        # into this same folder; nothing is imported while it runs, and a failed extraction is shown.
                        $ex = @($L | ForEach-Object { "$($_.extractionStatus)" } | Where-Object { $_ })
                        if ($ex -match 'RUNNING') { $J.message = 'JDownloader: extracting'; $J.stable = ''; $J.pct = '' }
                        elseif ($ex -match 'ERR') {
                            $J.problem = '1'; $J.pct = ''
                            $J.message = "JDownloader could not extract it ($(@($ex | Where-Object { $_ -match 'ERR' } | Select-Object -Unique) -join ', ')). If the archive has a password, enter it in JDownloader (package > Archive Password) and right-click > Archive(s) > Extract; or remove this"
                        } else { $J.message = 'JDownloader: downloaded' + $(if ($ex -match 'SUCCESSFUL') { ' and extracted' } else { '' }) + ', checking the video' }
                    }
                    elseif (-not @($open | Where-Object { $_.running })) {
                        $J.pct = ''
                        $why = @($open | Where-Object { -not (Test-JdLinkProblem $_) } | ForEach-Object { "$($_.status)".Trim() } | Where-Object { $_ } | Select-Object -Unique) -join '; '
                        $J.message = $(if ($why) { "JDownloader: $why" + $(if ($J.eta) { ", tries again in $($J.eta)" } else { '' }) } else { 'JDownloader: waiting to start' }) +
                                     $(if ($bad) { " ($($bad.Count) part(s) with a problem: $("$($bad[0].status)".Trim()))" } else { '' })
                        $J.eta = ''
                    }
                    else { $J.message = ('JDownloader: {0:N1} of {1:N1} GB' -f ($loaded / 1GB), ($total / 1GB)) + $(if ($bad) { " ($($bad.Count) part(s) with a problem: $("$($bad[0].status)".Trim()))" } else { '' }) }
                } elseif ($api -and $api.where -eq 'none' -and -not $vids -and ($J.seen -or ((-not $J.crawl -or -not (Test-Path -LiteralPath $J.crawl)) -and ((Get-Date) - [datetime]$J.added).TotalMinutes -ge 10))) {
                    $J.state = 'removed'; return      # removed in JDownloader
                }
                # JDownloader moves a .crawljob it has read out of the watched folder: still there means it is not reading it.
                if (-not $files -and $J.crawl -and (Test-Path -LiteralPath $J.crawl) -and ((Get-Date) - [datetime]$J.added).TotalMinutes -ge 1) {
                    $J.message = 'JDownloader has not taken the links: in JDownloader, Settings > Extension Modules > Folder Watch must be installed and on (then remove this and add it again)'
                }
                $sig = "$($J.bytes)|$busy|$($vids.Count)"
                if ($vids -and -not $busy -and $J.message -ne 'JDownloader: extracting' -and -not $J.problem) {
                    if ($J.stable -and ($J.stable -split '@')[0] -eq $sig) {
                        if (((Get-Date) - [datetime]($J.stable -split '@')[1]).TotalMinutes -ge 2) { Start-JobImport $J }
                    } else { $J.stable = "$sig@$(Get-Date -Format 's')" }
                } else { $J.stable = '' }
                if (((Get-Date) - [datetime]$J.added).TotalDays -gt 3 -and -not $vids -and -not $J.seen) { Complete-Job $J 'failed' 'Nothing arrived from JDownloader in 3 days' }
            }
        }
        'importing' {
            $c = Invoke-Arr $J.svc "/api/v3/command/$($J.cmd_id)"
            if ($c.status -in @('queued', 'started')) { return }
            if (@(Get-JobVideos $J.dir).Count -eq 0) { Complete-Job $J 'done' "In the library ($who imported it)" }
            else { Complete-Job $J 'failed' "$who did not import it: the file stays in $($J.dir) (see $who > Activity, or Wanted > Manual Import)"; }
        }
    }
}

function Get-ManualDownloads {
    $jobs = @(Get-ManualJobList)
    if (-not $ReadOnlyServer) {
        $changed = $false
        foreach ($j in $jobs) {
            if ($j.state -in @('sent', 'downloading', 'importing')) {
                $before = "$($j.state)|$($j.message)|$($j.pct)|$($j.bytes)|$($j.stable)|$($j.dl_id)|$($j.seen)|$($j.problem)"
                try { Update-ManualJob $j $jobs } catch { $j.message = "Waiting: $($_.Exception.Message)" }
                if ("$($j.state)|$($j.message)|$($j.pct)|$($j.bytes)|$($j.stable)|$($j.dl_id)|$($j.seen)|$($j.problem)" -ne $before) { $changed = $true }
            }
        }
        # Removed in JDownloader or in Radarr/Sonarr's queue: gone from here too.
        foreach ($j in @($jobs | Where-Object { $_.state -eq 'removed' })) {
            if ($j.dir -and (Test-Path -LiteralPath $j.dir)) { Remove-Item -LiteralPath $j.dir -Recurse -Force -ErrorAction SilentlyContinue }
            if (Get-Command Write-DashLog -ErrorAction SilentlyContinue) { Write-DashLog "manual download removed outside the app: $($j.label)" }
        }
        $jobs = @($jobs | Where-Object { $_.state -ne 'removed' })
        if ($changed) { Save-ManualJobList $jobs }
    }
    $jd = Get-JDownloader
    return [ordered]@{
        jobs = @($jobs | Sort-Object added -Descending | Select-Object id, how, kind, label, link, parts, state, message, added, finished, pct, eta, problem)
        folder = (Get-MdRoot); folder_set = [bool]((Get-DashConfig).manual_dir)
        tools = [ordered]@{ jdownloader = [bool]$jd; jd_watch = [bool]($jd -and $jd.watching); jd_api = [bool]($jd -and $jd.api); ytdlp = (Test-Path (Join-Path $script:MdTools 'yt-dlp.exe')); ffmpeg = [bool](Get-FfmpegDir) }
    }
}

function Remove-ManualDownload([string]$Id) {
    $jobs = @(Get-ManualJobList)
    $j = $jobs | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if (-not $j) { throw 'Not found' }
    if ($j.how -eq 'video' -and (Test-JobProcess $j)) { Stop-Process -Id ([int]$j.pid) -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 }
    $also = ''
    if ($j.how -eq 'files') {
        $jd = Get-JDownloader
        if ($jd) { Remove-Item -LiteralPath (Join-Path $jd.watch "ksl-$Id.crawljob") -Force -ErrorAction SilentlyContinue }
        $api = if ($j.state -eq 'downloading') { Get-JdJob $j } else { $null }
        if ($api -and $api.where -ne 'none') {
            $ids = @($api.packages | ForEach-Object { [long]$_.uuid })
            # removeLinks(linkIds, packageIds): whole packages, so no link ids.
            $params = New-Object System.Collections.ArrayList
            [void]$params.Add([long[]]@()); [void]$params.Add([long[]]$ids)
            $path = if ($api.where -eq 'downloads') { 'downloadsV2/removeLinks' } else { 'linkgrabberv2/removeLinks' }
            try { Invoke-JdApi $api.port $path $params.ToArray() | Out-Null; $also = 'jd' }
            catch { $also = 'jd-failed' }
            Start-Sleep -Milliseconds 500
        } elseif ($j.state -eq 'downloading' -and -not $api) { $also = 'jd-unknown' }
    }
    if ($j.how -eq 'torrent' -and $j.state -eq 'sent') {
        $also = 'arr-unknown'
        try {
            $qi = Find-ArrQueueItem $j $jobs
            if ($qi) { Invoke-Arr $j.svc "/api/v3/queue/$($qi.id)?removeFromClient=true&blocklist=false" 'DELETE' | Out-Null; $also = 'arr' }
        } catch { }
    }
    if ($j.dir -and $j.state -ne 'failed' -and (Test-Path -LiteralPath $j.dir)) { Remove-Item -LiteralPath $j.dir -Recurse -Force -ErrorAction SilentlyContinue }
    foreach ($f in "$Id.log", "$Id.err") { Remove-Item -LiteralPath (Join-Path $script:MdLogs $f) -Force -ErrorAction SilentlyContinue }
    Save-ManualJobList @($jobs | Where-Object { $_.id -ne $Id })
    $who = if ($j.svc -eq 'radarr') { 'Radarr' } else { 'Sonarr' }
    return $(switch ($also) {
        'jd' { 'Removed here and in JDownloader.' }
        'jd-failed' { 'Removed here. JDownloader did not take the removal: remove it there too.' }
        'jd-unknown' { 'Removed here. If JDownloader already took it, remove it there too (turn on its local API so this happens by itself).' }
        'arr' { "Removed here and from $who's queue and its download client." }
        'arr-unknown' { "Removed here. It was not found in $who's queue: if it is still downloading, remove it there." }
        default { 'Removed.' } })
}

function Get-DemoManualDownloads {
    return [ordered]@{
        jobs = @([pscustomobject]@{ id = 'd1'; how = 'video'; kind = 'episode'; label = 'Ruido S01E04'; link = 'https://www.rtp.pt/play/p0000/ruido'; parts = 1; state = 'downloading'; message = 'yt-dlp: 1.21GiB'; added = (Get-Date).AddMinutes(-6).ToString('s'); finished = ''; pct = '42.7'; eta = '03:12' },
                 [pscustomobject]@{ id = 'd2'; how = 'files'; kind = 'movie'; label = 'The Cycle (2026)'; link = 'https://nitroflare.com/view/X/The.Cycle.part1.rar'; parts = 2; state = 'downloading'; message = 'JDownloader: Infringing file: Not downloadable via Real-Debrid (fix it in JDownloader, or remove this)'; added = (Get-Date).AddMinutes(-40).ToString('s'); finished = ''; pct = ''; eta = ''; problem = '1' },
                 [pscustomobject]@{ id = 'd3'; how = 'torrent'; kind = 'movie'; label = 'Bugonia (2025)'; link = 'magnet:?xt=urn:btih:demo'; parts = 1; state = 'sent'; message = "Sent to Radarr's download client; it shows in its queue below"; added = (Get-Date).AddHours(-2).ToString('s'); finished = ''; pct = ''; eta = '' },
                 [pscustomobject]@{ id = 'd4'; how = 'video'; kind = 'episode'; label = 'Ruido S01E03'; link = 'https://www.rtp.pt/play/p0000/ruido'; parts = 1; state = 'done'; message = 'In the library (Sonarr imported it)'; added = (Get-Date).AddDays(-1).ToString('s'); finished = (Get-Date).AddDays(-1).AddMinutes(20).ToString('s'); pct = ''; eta = '' })
        folder = 'D:\Downloads\Kodi Shared Library'; folder_set = $true
        tools = [ordered]@{ jdownloader = $true; jd_watch = $true; ytdlp = $true; ffmpeg = $false }
    }
}

function Find-DemoManualTarget([string]$Kind, [string]$Term) {
    if ($Kind -eq 'movie') {
        return @([pscustomobject]@{ kind = 'movie'; id = 0; title = 'The Cycle'; year = 2026; ext = 1001; poster = $null; in_arr = $false },
                 [pscustomobject]@{ kind = 'movie'; id = 7; title = 'Bugonia'; year = 2025; ext = 1002; poster = $null; in_arr = $true })
    }
    return @([pscustomobject]@{ kind = 'series'; id = 3; title = 'Ruido'; year = 2025; ext = 2001; poster = $null; in_arr = $true })
}
