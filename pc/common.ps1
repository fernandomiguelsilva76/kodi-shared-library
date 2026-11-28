# Helpers shared by the Kodi Shared Library server scripts.

$script:KslRoot = 'C:\ProgramData\KodiSharedLibrary'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Step([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "    OK  $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text){ Write-Host "    !!  $Text" -ForegroundColor Yellow }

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

function Find-MyIni {
    $svc = Get-MariaDBService
    if ($svc -and $svc.PathName -match '--defaults-file="?([^"]+?)"?(\s|$)') {
        if (Test-Path $Matches[1]) { return $Matches[1] }
    }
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
    $text = "[client]`r`nuser=$User`r`npassword=$Password`r`nhost=127.0.0.1`r`nport=$Port`r`n"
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

function Protect-Folder([string]$Path) {
    # Only Administrators and SYSTEM can read it (passwords live here).
    & icacls $Path /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
}
