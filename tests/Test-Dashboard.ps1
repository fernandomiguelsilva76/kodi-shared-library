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
    if ($Sql -match '^SELECT (\(SELECT COUNT|COUNT\(|IFNULL\(SUM|IFNULL\(MAX)') { return ,@(,@('1', '1', '1', '1', '1')) }
    if ($Sql -match 'guard_override') { return ,@(,@('', '0', '')) }
    # The right columns for the queries whose values are converted or mapped to files.
    $row = if ($Sql -match '^SELECT idMovie') { @('5', 'One', '2020', '2026-01-01', '300', 'nfs://pc/x/MEDIA/MOVIES/One (2020)/', 'One (2020).mkv') }
           elseif ($Sql -match '^SELECT idShow') { @('7', 'Show', '2026-01-01', '300', 'nfs://pc/x/MEDIA/SERIES/Show/', '10') }
           elseif ($Sql -match "^SELECT 'movie'") { @('movie', 'One (2020)', 'nfs://pc/x/MEDIA/MOVIES/One (2020)/', 'One (2020).mkv', '11') }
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
        [pscustomobject]@{ title = "T$i"; year = 2025; digitalRelease = '2026-12-05T00:00:00Z'; hasFile = $false
                           series = [pscustomobject]@{ title = "S$i" }; seasonNumber = 1; episodeNumber = $i + 1; airDateUtc = '2026-12-01T09:00:00Z'
                           movie = [pscustomobject]@{ title = "M$i"; year = 2025 }; episode = [pscustomobject]@{ seasonNumber = 1; episodeNumber = 2 }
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

foreach ($n in 0, 1, 2) {
    $script:Rows = $n
    $label = "[$n rows]"
    $ov = ConvertTo-Json -InputObject (Get-Overview) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'in_progress', 'clients', 'tasks', 'sources', 'guard.limits', 'guard.recent', 'backups.copies') { Assert-List $ov $p "overview $label" }
    $st = ConvertTo-Json -InputObject (Get-Stats) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'added', 'watched', 'by_tv', 'genres', 'waiting') { Assert-List $st $p "stats $label" }
    $hl = ConvertTo-Json -InputObject (Get-Health) -Depth 6 | ConvertFrom-Json
    foreach ($p in 'missing', 'duplicates', 'no_subtitles', 'not_in_library', 'shares') { Assert-List $hl $p "health $label" }
    $ar = ConvertTo-Json -InputObject (Get-ArrOverview) -Depth 6 | ConvertFrom-Json
    if ($ar.radarr.error -or $ar.sonarr.error) { Write-Host "FAIL arr $label error: $($ar.radarr.error) $($ar.sonarr.error)"; $fail++ }
    foreach ($p in 'radarr.upcoming', 'radarr.queue', 'sonarr.upcoming', 'sonarr.queue') { Assert-List $ar $p "arr $label" }
    if ($n -ge 1 -and $ar.sonarr.upcoming[0].title -notmatch '^S0 S01E01') { Write-Host "FAIL arr $label sonarr title: $($ar.sonarr.upcoming[0].title)"; $fail++ }
    if ($n -ge 1 -and -not (@($ar.radarr.upcoming | ForEach-Object title) -contains 'T0 (2025)')) { Write-Host "FAIL arr $label radarr titles: $(@($ar.radarr.upcoming | ForEach-Object title) -join ', ')"; $fail++ }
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
Remove-Item $tmp -Recurse -Force
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL OK' }
