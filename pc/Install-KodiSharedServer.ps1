#Requires -Version 5.1
<#
.SYNOPSIS
  Sets up this PC as the Kodi Shared Library server. Normally run by KodiSharedLibrary-Setup.exe.

.DESCRIPTION
  - Installs MariaDB (via winget) if it is not there yet, and tunes it for Kodi.
  - Creates the control/safeguard schema (kodi_shared) and the 'kodi' and 'kodi_backup' accounts.
  - Opens the port in Windows Firewall for the local network only.
  - Schedules a daily backup (keeps the last 30).
  - Writes kodi-shared-library.json into the NFS shared folder(s) so the TV add-on configures
    itself, and copies the add-on zips there.
  Safe to run again (for example to add another shared folder).

.PARAMETER SharePath
  Local folder(s) the TVs see over NFS, separated by ';' (e.g. "D:\Movies;E:\TV").

.PARAMETER NoPause
  Close when done instead of waiting for Enter (the installer uses it).

.PARAMETER ResultFile
  Where to write the error and the warnings, for the installer to show them in a message.
#>
[CmdletBinding()]
param(
    [string]$SharePath,
    [int]$Port = 3306,
    [string]$AddonDir,
    [switch]$NoPause,
    [string]$ResultFile
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$Root = $script:KslRoot
if (-not $AddonDir) { $AddonDir = Join-Path $PSScriptRoot 'addons' }

# The whole console output is also kept in setup.log (folder only administrators can read).
try {
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    Protect-Folder $Root
    Start-Transcript -Path (Join-Path $Root 'setup.log') -Force | Out-Null
} catch { }

function Exit-Script([int]$Code, [string]$ErrorText) {
    if ($ResultFile) {
        $lines = @()
        if ($ErrorText) { $lines += "ERROR: $ErrorText"; $lines += '' }
        foreach ($w in $script:KslWarnings) { $lines += "- $w" }
        try { [IO.File]::WriteAllLines($ResultFile, [string[]]$lines, [Text.Encoding]::Default) } catch { }
    }
    try { Stop-Transcript | Out-Null } catch { }
    if (-not $NoPause) { Read-Host "`nPress Enter to close" | Out-Null }
    exit $Code
}

try {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'This script must run as Administrator.' }

    Write-Host '=== Kodi Shared Library - server setup ===' -ForegroundColor White

    # --- 1. Data folder and secrets -----------------------------------------------
    Write-Step 'Data folder'
    New-Item -ItemType Directory -Force -Path $Root, (Join-Path $Root 'backups') | Out-Null
    Protect-Folder $Root
    Write-Ok $Root

    function New-Password([int]$Length = 24) {
        $chars = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
        $bytes = New-Object byte[] $Length
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
    }

    $secretsFile = Join-Path $Root 'secrets.json'
    if (Test-Path $secretsFile) {
        $secrets = Get-Content $secretsFile -Raw | ConvertFrom-Json
        Write-Ok 'Reusing existing credentials'
    } else {
        $secrets = [pscustomobject]@{
            root_password   = New-Password
            kodi_password   = New-Password
            backup_password = New-Password
            port            = $Port
        }
    }

    # --- 2. MariaDB ------------------------------------------------------------------
    Write-Step 'MariaDB'
    $bin = Find-MariaDBBin
    $installedNow = $false
    if (-not $bin) {
        if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
            throw 'winget is not available. Install "App Installer" from the Microsoft Store and run setup again.'
        }
        Write-Host '    Installing MariaDB with winget (this can take a few minutes)...'
        $override = "/qn SERVICENAME=MariaDB PORT=$($secrets.port) PASSWORD=$($secrets.root_password)"
        & winget install --id MariaDB.Server --exact --silent --accept-package-agreements --accept-source-agreements --override $override
        $bin = Find-MariaDBBin
        if (-not $bin) { throw 'MariaDB did not get installed. See the winget output above.' }
        $installedNow = $true
        Write-Ok "Installed in $bin"
    } else {
        Write-Ok "Already installed in $bin"
    }

    $svc = Get-Service MariaDB -ErrorAction SilentlyContinue
    if ($svc) {
        Set-Service MariaDB -StartupType Automatic
        if ($svc.Status -ne 'Running') { Start-Service MariaDB }
        Write-Ok 'MariaDB service running, starts with Windows'
    } else {
        Write-Warn2 'No "MariaDB" service found. Make sure the server is running and starts with Windows.'
    }

    $rootCnf = Join-Path $Root 'root.cnf'
    Write-ClientCnf $rootCnf 'root' $secrets.root_password $secrets.port
    if (-not (Test-MariaLogin $bin $rootCnf)) {
        if ($installedNow) { throw 'MariaDB was installed but the root login does not work.' }
        Write-Warn2 'MariaDB was already installed. I need its root password.'
        $sec = Read-Host '    MariaDB root password' -AsSecureString
        $secrets.root_password = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        Write-ClientCnf $rootCnf 'root' $secrets.root_password $secrets.port
        if (-not (Test-MariaLogin $bin $rootCnf)) { throw 'Wrong root password.' }
    }
    $secrets | ConvertTo-Json | Set-Content -Path $secretsFile -Encoding UTF8
    Write-Ok 'Admin access to MariaDB confirmed'

    # --- 3. Network --------------------------------------------------------------------
    Write-Step 'Network'
    $net = Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' } | Select-Object -First 1
    if (-not $net) { throw 'No active network connection found.' }
    $ipInfo = $net.IPv4Address | Select-Object -First 1
    $ip = $ipInfo.IPAddress
    $o = $ip.Split('.')
    $kodiHost = if ($ipInfo.PrefixLength -ge 24) { "$($o[0]).$($o[1]).$($o[2]).%" } else { '%' }
    Write-Ok "This PC: $ip (TVs may connect from $kodiHost)"
    Write-Host '    Tip: reserve this IP in your router (DHCP reservation) so it never changes.' -ForegroundColor DarkGray

    # --- 4. Schema and accounts -----------------------------------------------------------
    Write-Step 'Control and safeguard database'
    $schema = Get-Content (Join-Path $PSScriptRoot 'schema.sql') -Raw
    $schema = $schema.Replace('__KODI_HOST__', $kodiHost).Replace('__KODI_PW__', $secrets.kodi_password).
        Replace('__BACKUP_PW__', $secrets.backup_password).Replace('__ROOT_PW__', $secrets.root_password)
    Invoke-MariaSql $bin $rootCnf $schema | Out-Null
    Write-ClientCnf (Join-Path $Root 'backup.cnf') 'kodi_backup' $secrets.backup_password $secrets.port
    Write-Ok 'kodi_shared ready; accounts kodi and kodi_backup ready'

    # --- 5. Performance tuning for Kodi -------------------------------------------------
    Write-Step 'Performance tuning'
    $ini = Find-MyIni
    if ($ini) {
        $tuning = [ordered]@{
            'skip-name-resolve'      = $null  # no reverse DNS lookup on every TV connection
            'optimizer_search_depth' = '1'    # Kodi's library views have many joins; avoids slow query planning
            # No encryption on the home network: MariaDB 11.4+ encrypts every connection by default, and Kodi opens
            # dozens of short connections for each library list. Setting up encryption on each one, on a TV's CPU,
            # made lists take about a second (Kodi's "Loading" dialog, which also takes the focus away). Measured:
            # each connection went from about 2.3 s to 0.25 s.
            'skip-ssl'               = $null
            # Query cache: the result of each library read is kept and given back from memory when the same query
            # comes again (Kodi sends the same text for the same list); any write to a table drops what was kept
            # for it, so a new title, a watched mark or a resume point shows at once. The TV shows and seasons
            # lists took 55 to 90 ms each on the server; small enough home use that the cache's lock is no issue.
            'query_cache_type'       = '1'
            'query_cache_size'       = '64M'
        }
        $lines = [Collections.Generic.List[string]](Get-Content $ini)
        $start = $lines.FindIndex([Predicate[string]]{ param($l) $l.Trim() -ieq '[mysqld]' })
        if ($start -ge 0) {
            $end = $lines.FindIndex($start + 1, [Predicate[string]]{ param($l) $l.Trim().StartsWith('[') })
            if ($end -lt 0) { $end = $lines.Count }
            $section = $lines.GetRange($start + 1, $end - $start - 1)
            $added = @()
            foreach ($k in $tuning.Keys) {
                $present = $section | Where-Object { $_ -match "^\s*$([regex]::Escape($k))\s*(=|$)" }
                if (-not $present) {
                    $line = if ($null -eq $tuning[$k]) { $k } else { "$k=$($tuning[$k])" }
                    $lines.Insert($start + 1, $line)
                    $added += $line
                }
            }
            if ($added) {
                $backupIni = "$ini.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
                Copy-Item $ini $backupIni
                [IO.File]::WriteAllLines($ini, $lines, $script:Utf8NoBom)
                Restart-Service MariaDB
                Start-Sleep -Seconds 3
                if (Test-MariaLogin $bin $rootCnf) {
                    Write-Ok "Added to my.ini: $($added -join ', ')"
                } else {
                    Copy-Item $backupIni $ini -Force
                    Restart-Service MariaDB
                    Write-Warn2 'Tuning made the login fail, so it was reverted. Everything else still works.'
                }
            } else {
                Write-Ok 'Already tuned'
            }
        } else {
            Write-Warn2 "No [mysqld] section in $ini; tuning skipped."
        }
    } else {
        Write-Warn2 'my.ini not found; tuning skipped.'
    }

    # --- 6. Firewall ------------------------------------------------------------------------
    Write-Step 'Firewall'
    $ruleName = 'Kodi Shared Library (MariaDB)'
    Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $secrets.port `
        -RemoteAddress LocalSubnet -Action Allow -Profile Any | Out-Null
    Write-Ok "Port $($secrets.port) open to the local network only"

    # --- 7. Backups: agent that follows the settings and requests made on the TVs ----------------
    Write-Step 'Backups'
    foreach ($f in 'common.ps1', 'Backup-KodiDatabase.ps1', 'Restore-KodiDatabase.ps1', 'Sync-KodiBackups.ps1', 'DashboardFeatures.ps1', 'LibraryMedia.ps1', 'ManualDownloads.ps1') {
        Copy-Item (Join-Path $PSScriptRoot $f) (Join-Path $Root $f) -Force
    }
    # The old fixed 04:00 task is replaced by the agent (daily time and copies kept are set on the TVs).
    Unregister-ScheduledTask -TaskName 'Kodi Shared Library Backup' -Confirm:$false -ErrorAction SilentlyContinue
    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Root\Sync-KodiBackups.ps1`""
    $every     = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 15)
    $atStart   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    Register-ScheduledTask -TaskName 'Kodi Shared Library Agent' -Action $action -Trigger @($every, $atStart) `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Ok 'Agent scheduled every 15 minutes: daily backup (04:00 by default), requests from the TVs'
    & (Join-Path $Root 'Backup-KodiDatabase.ps1') -Reason 'setup'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'Sync-KodiBackups.ps1')
    if ($LASTEXITCODE -eq 0) { Write-Ok 'Backup list published for the TVs' }
    else { Write-Warn2 "The agent reported a problem; see $Root\agent.log" }

    # --- 8. Shared folders: config for the TVs + add-on zips -----------------------------------
    Write-Step 'NFS shared folders'
    if (-not $SharePath) {
        Write-Host '    Enter the folder on this PC that the TVs see over NFS (the root of the share).'
        Write-Host '    Several folders: separate with ;  (e.g. D:\Movies;E:\TV)'
        $SharePath = Read-Host '    Folder(s)'
    }
    $folders = $SharePath.Split(';') | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ } |
        ForEach-Object { if ($_ -match '^[A-Za-z]:$') { "$_\" } else { $_ } }

    $config = [ordered]@{
        format      = 1
        host        = $ip
        port        = [int]$secrets.port
        user        = 'kodi'
        password    = $secrets.kodi_password
        server_name = $env:COMPUTERNAME
        created     = (Get-Date).ToString('s')
    }
    $configJson = $config | ConvertTo-Json
    $zips = @(Get-ChildItem $AddonDir -Filter '*.zip' -ErrorAction SilentlyContinue)
    $written = 0
    foreach ($p in $folders) {
        if (-not (Test-Path $p -PathType Container)) { Write-Warn2 "Folder not found, skipped: $p"; continue }
        [IO.File]::WriteAllText((Join-Path $p 'kodi-shared-library.json'), $configJson, $script:Utf8NoBom)
        foreach ($z in $zips) { Copy-Item $z.FullName (Join-Path $p $z.Name) -Force }
        Write-Ok "Config$(if ($zips) { ' and add-on zips' }) written to $p"
        $written++
    }
    if ($written -eq 0) { Write-Warn2 'No shared folder was set up. The add-on will ask for the server details by hand.' }

    # --- 9. PC dashboard: shared folders (cleanup, file health) and the phone version -------------
    Write-Step 'Dashboard'
    $dashFile = Join-Path $Root 'dashboard.json'
    $dash = if (Test-Path $dashFile) { Get-Content $dashFile -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
    $valid = @($folders | Where-Object { Test-Path $_ -PathType Container })
    if ($valid) {
        if ($dash.PSObject.Properties['shares']) { $dash.shares = $valid } else { $dash | Add-Member -NotePropertyName shares -NotePropertyValue $valid }
        [IO.File]::WriteAllText($dashFile, ($dash | ConvertTo-Json -Depth 6), $script:Utf8NoBom)
    }
    # Read-only phone version: starts with Windows, but only serves when turned on in the dashboard (Settings).
    $phAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSScriptRoot\Start-KodiDashboard.ps1`" -ReadOnlyServer"
    $phSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
    # Also every 5 minutes: if it ever stopped, it is back within 5 minutes (IgnoreNew: never two at once).
    $phEvery = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName 'Kodi Shared Library Phone Dashboard' -Action $phAction -Trigger @((New-ScheduledTaskTrigger -AtStartup), $phEvery) `
        -Principal $principal -Settings $phSettings -Force | Out-Null
    # Restart it so it runs the code this setup just installed (a running copy keeps the old code in memory).
    Stop-ScheduledTask -TaskName 'Kodi Shared Library Phone Dashboard' -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*Start-KodiDashboard.ps1*-ReadOnlyServer*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    if ($dash.phone.enabled) { Start-ScheduledTask -TaskName 'Kodi Shared Library Phone Dashboard'; Write-Ok 'Phone dashboard restarted with this version' }
    else { Write-Ok 'Phone dashboard ready (turn it on in the dashboard, Settings)' }

    # Full PC dashboard: always running, started when the user who ran this setup signs in to Windows (it needs
    # administrator rights, so it runs elevated as that user, never as SYSTEM: the Recycle Bin and the browser are
    # theirs). Every 5 minutes too, so it comes back if it ever stopped. The Start menu shortcut just opens it.
    $pcUser = "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)"
    if (-not $pcUser) { $pcUser = "$env:USERDOMAIN\$env:USERNAME" }
    $pcAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSScriptRoot\Start-KodiDashboard.ps1`" -AlwaysOn"
    $pcEvery = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
    $pcSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    try {
        Register-ScheduledTask -TaskName 'Kodi Shared Library PC Dashboard' -Action $pcAction -Trigger @((New-ScheduledTaskTrigger -AtLogOn -User $pcUser), $pcEvery) `
            -Principal (New-ScheduledTaskPrincipal -UserId $pcUser -LogonType Interactive -RunLevel Highest) -Settings $pcSettings -Force | Out-Null
        # Restart it with the code this setup just installed (a dashboard opened from the Start menu too).
        Stop-ScheduledTask -TaskName 'Kodi Shared Library PC Dashboard' -ErrorAction SilentlyContinue
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -like '*Start-KodiDashboard.ps1*' -and $_.CommandLine -notlike '*-ReadOnlyServer*' } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        # The task can still show as running for a moment after its process ended; a start then is silently
        # dropped (IgnoreNew) and the dashboard only came back with the 5-minute trigger. Wait for it to settle.
        for ($i = 0; $i -lt 20 -and (Get-ScheduledTask -TaskName 'Kodi Shared Library PC Dashboard' -ErrorAction SilentlyContinue).State -eq 'Running'; $i++) {
            Start-Sleep -Milliseconds 500
        }
        Start-ScheduledTask -TaskName 'Kodi Shared Library PC Dashboard' -ErrorAction SilentlyContinue
        $running = ''
        for ($i = 0; $i -lt 30 -and -not $running; $i++) {
            Start-Sleep -Seconds 1
            try { $running = "$((Invoke-RestMethod 'http://localhost:8791/api/ping' -TimeoutSec 2 -UseBasicParsing).version)" } catch { }
        }
        if ($running) { Write-Ok "PC dashboard running (version $running); it also starts with Windows (when $pcUser signs in)" }
        else { Write-Warn2 "The PC dashboard did not answer yet; it starts within 5 minutes (and with Windows, when $pcUser signs in)" }
    } catch { Write-Warn2 "The PC dashboard could not be set to start with Windows: $($_.Exception.Message)" }

    Write-Host "`n=== Server ready ===" -ForegroundColor Green
    Write-Host @"
On each TV (once):
  1. Kodi > Settings > System > Add-ons > enable "Unknown sources".
  2. Kodi > Add-ons > Install from zip file > open the NFS movies folder >
     pick repository.kodisharedlibrary-*.zip, then Install from repository >
     Kodi Shared Library > Services > Shared Video Library.
  3. Open "Shared Video Library" (Add-ons > Program add-ons) and choose "Set up this TV".
Start with the TV that has the most complete library.

Credentials and backups: $Root (Administrators only).
"@
    Exit-Script 0
}
catch {
    Write-Host "`nERROR: $($_.Exception.Message)" -ForegroundColor Red
    Exit-Script 1 $_.Exception.Message
}
