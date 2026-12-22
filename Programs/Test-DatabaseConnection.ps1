# ============================================================
# Test-DatabaseConnection.ps1 - SQL Server connectivity test
# ============================================================

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DatabaseModule = Join-Path $ScriptDir 'Database.ps1'
$ConfigPath = Join-Path (Split-Path -Parent $ScriptDir) 'Config\database.json'

if (-not (Test-Path -LiteralPath $DatabaseModule -PathType Leaf)) {
    throw "Database.ps1 not found: $DatabaseModule"
}

. $DatabaseModule

try {
    $config = Get-DatabaseConfig -ConfigPath $ConfigPath

    if (-not [bool]$config.Enabled) {
        Write-Host 'Database logging is disabled in Config\database.json.'
        exit 0
    }

    [void](Initialize-Database -ConfigPath $ConfigPath)

    if (Test-DatabaseConnection) {
        if (-not (Test-DatabaseWrite)) {
            $last = Get-LastDatabaseError
            if ([string]::IsNullOrWhiteSpace([string]$last)) { $last = 'Connection succeeded, but INSERT permission/schema validation failed.' }
            throw "SQL Server connection succeeded, but database log INSERT test failed: $last"
        }

        $serverText = [string]$config.Server
        if ([int]$config.Port -gt 0 -and $serverText -notmatch '\\' -and $serverText -notmatch ',\s*\d+$') {
            $serverText = "{0},{1}" -f $serverText, [int]$config.Port
        }
        Write-Host "SUCCESS: Connected to SQL Server $serverText, database '$($config.DatabaseName)'."
        Write-Host "SUCCESS: INSERT permission verified (rolled back) on dbo.ApplicationLogs and dbo.WatchdogLogs."
        exit 0
    }

    $last = Get-LastDatabaseError
    if ([string]::IsNullOrWhiteSpace([string]$last)) { $last = 'Unknown connection error.' }
    throw $last
}
catch {
    Write-Error "SQL Server connection test failed: $($_.Exception.Message)"
    exit 1
}
