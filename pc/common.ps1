# Helpers shared by the Kodi Shared Library server scripts.

$script:KslRoot = 'C:\ProgramData\KodiSharedLibrary'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Step([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "    OK  $Text" -ForegroundColor Green }
# Warnings are also kept, so a setup run by the installer can show them in a message when its window closes.
$script:KslWarnings = New-Object System.Collections.Generic.List[string]
function Write-Warn2([string]$Text){ Write-Host "    !!  $Text" -ForegroundColor Yellow; $script:KslWarnings.Add($Text) }

function Get-MariaDBService {
    Get-CimInstance Win32_Service -Filter "Name='MariaDB'" -ErrorAction SilentlyContinue
}

function Find-MariaDBBin {
    $candidates = @()
    $svc = Get-MariaDBService
    if ($svc -and $svc.PathName) {
        $exe = $svc.PathName -replace '^"([^"]+)".*$', '$1'
        $candidates += (Split-Path $exe -Parent)
    }
    $candidates += Get-ChildItem 'C:\Program Files\MariaDB*\bin' -Directory -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | ForEach-Object { $_.FullName }
    foreach ($dir in $candidates) {
        if ((Test-Path (Join-Path $dir 'mariadb.exe')) -or (Test-Path (Join-Path $dir 'mysql.exe'))) { return $dir }
    }
    return $null
}

# Path of the --defaults-file in a service command line. The installer writes it as
#   "...\mysqld.exe" "--defaults-file=C:\Program Files\MariaDB 11.4\data\my.ini" "MariaDB"
# so the path has spaces and the quote is before the option; other forms are handled too.
function Get-DefaultsFileFromCommand([string]$CommandLine) {
    foreach ($pattern in @('"--defaults-file=([^"]+)"', '--defaults-file="([^"]+)"', '--defaults-file=(\S+)')) {
        if ($CommandLine -match $pattern) { return $Matches[1] }
    }
    return $null
}

function Find-MyIni {
    $svc = Get-MariaDBService
    if ($svc -and $svc.PathName) {
        $path = Get-DefaultsFileFromCommand $svc.PathName
        if ($path -and (Test-Path $path)) { return $path }
    }
    # Fallback: the usual place of a MariaDB installed by its MSI.
    $guess = Get-ChildItem 'C:\Program Files\MariaDB*\data\my.ini' -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($guess) { return $guess.FullName }
    return $null
}

function Get-MariaTool([string]$BinDir, [string[]]$Names) {
    foreach ($n in $Names) {
        $p = Join-Path $BinDir $n
        if (Test-Path $p) { return $p }
    }
    throw "Could not find any of: $($Names -join ', ') in $BinDir"
}

function Write-ClientCnf([string]$Path, [string]$User, [string]$Password, [int]$Port) {
    # skip-ssl: the server has encryption off (see the tuning in Install-KodiSharedServer.ps1); newer clients would
    # otherwise insist on it.
    $text = "[client]`r`nuser=$User`r`npassword=$Password`r`nhost=127.0.0.1`r`nport=$Port`r`nskip-ssl`r`n"
    [IO.File]::WriteAllText($Path, $text, $script:Utf8NoBom)
}

function Test-MariaLogin([string]$BinDir, [string]$Cnf) {
    $client = Get-MariaTool $BinDir @('mariadb.exe', 'mysql.exe')
    & $client "--defaults-extra-file=$Cnf" '-e' 'SELECT 1' *> $null
    return ($LASTEXITCODE -eq 0)
}

# Runs SQL (DELIMITER allowed) through the mariadb client, with credentials in a .cnf file.
function Invoke-MariaSql([string]$BinDir, [string]$Cnf, [string]$Sql) {
    $client = Get-MariaTool $BinDir @('mariadb.exe', 'mysql.exe')
    $tmp = Join-Path $script:KslRoot ("tmp-" + [guid]::NewGuid().ToString('N') + ".sql")
    [IO.File]::WriteAllText($tmp, $Sql, $script:Utf8NoBom)
    try {
        $src = $tmp -replace '\\', '/'
        $out = & $client "--defaults-extra-file=$Cnf" '--batch' '--skip-column-names' '-e' "source $src" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "MariaDB error: $($out -join "`n")" }
        return $out
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# Runs one SQL statement and returns rows as string arrays (tab-separated output).
# Use single quotes only inside $Sql (Windows PowerShell mangles double quotes passed to programs).
function Invoke-MariaQuery([string]$BinDir, [string]$Cnf, [string]$Sql) {
    $client = Get-MariaTool $BinDir @('mariadb.exe', 'mysql.exe')
    $out = & $client "--defaults-extra-file=$Cnf" '--batch' '--skip-column-names' '--raw' '-e' $Sql 2>&1
    if ($LASTEXITCODE -ne 0) { throw "MariaDB error: $($out -join ' ')" }
    $rows = @()
    foreach ($line in @($out)) {
        if ($null -ne $line -and "$line" -ne '') { $rows += ,([string]$line -split "`t") }
    }
    return ,$rows
}

# Makes a value safe to put between single quotes in SQL.
function ConvertTo-SqlText([string]$Text, [int]$Max = 250) {
    $t = ($Text -replace "[^\w\s\.\:\-\(\)\[\]@,/]", '')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) }
    return $t
}

# Adds an entry to the library history (kodi_shared.activity). Never throws: history is best effort.
function Add-Activity([string]$BinDir, [string]$Cnf, [string]$Kind, [string]$Item, [string]$Detail = '') {
    try {
        Invoke-MariaQuery $BinDir $Cnf ("INSERT INTO kodi_shared.activity (ts, kind, item, detail, client) VALUES " +
            "(NOW(3), '$(ConvertTo-SqlText $Kind 32)', '$(ConvertTo-SqlText $Item 500)', '$(ConvertTo-SqlText $Detail 250)', 'PC')") | Out-Null
    } catch { }
}

function Protect-Folder([string]$Path) {
    # Only Administrators and SYSTEM can read it (passwords live here).
    & icacls $Path /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
}
