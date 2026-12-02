#Requires -Version 5.1
<#
.SYNOPSIS
  Removes what setup added around MariaDB: the backup task and the firewall rule.
  It never deletes the library, the backups or MariaDB itself.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Continue'

Unregister-ScheduledTask -TaskName 'Kodi Shared Library Backup' -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'Kodi Shared Library Agent' -Confirm:$false -ErrorAction SilentlyContinue
Stop-ScheduledTask -TaskName 'Kodi Shared Library Phone Dashboard' -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'Kodi Shared Library Phone Dashboard' -Confirm:$false -ErrorAction SilentlyContinue
Stop-ScheduledTask -TaskName 'Kodi Shared Library PC Dashboard' -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'Kodi Shared Library PC Dashboard' -Confirm:$false -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*Start-KodiDashboard.ps1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-NetFirewallRule -DisplayName 'Kodi Shared Library (phone dashboard)' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Get-NetFirewallRule -DisplayName 'Kodi Shared Library (MariaDB)' -ErrorAction SilentlyContinue | Remove-NetFirewallRule

Write-Host @'
Removed the daily backup task and the firewall rule.
Kept on purpose (remove by hand if you really want to):
  - MariaDB and the shared library databases (Settings > Apps > MariaDB to uninstall)
  - Credentials and backups in C:\ProgramData\KodiSharedLibrary
Before removing them, use "Switch this TV back to the local library" in the add-on on every TV.
'@
