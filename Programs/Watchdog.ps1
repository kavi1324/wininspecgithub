# ============================================================
# Watchdog.ps1
# Monitors the InSpec Portal app (main.ps1) and keeps it alive.
#
# Logging destinations:
#   1. SQL Server WatchdogLogs table (primary when enabled/configured)
#   2. logs\watchdog_yyyyMMdd.log (local fallback / diagnostics)
#
# Database credentials and server details are NEVER hard-coded here.
# They are read from ..\Config\database.json.
# ============================================================

param(
    [int]$PortToCheck = $(if ($env:PORT) { [int]$env:PORT } else { 5000 }),
    [int]$IntervalSeconds = 300,
    # A healthy check is logged only when the state changes and then once per
    # this many minutes (config: WatchdogHeartbeatMinutes). Failures and restarts
    # are always logged.
    [int]$HeartbeatMinutes = 120
)

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$MainScript = Join-Path $ScriptDir "main.ps1"
$LogDir = Join-Path $ScriptDir "logs"
$LogRetentionDays = 15
$script:LastCleanupCheck = Get-Date
$ServiceName = "InSpecPortal"
$DatabaseConfigPath = Join-Path (Split-Path -Parent $ScriptDir) "Config\database.json"
$DatabaseModulePath = Join-Path $ScriptDir "Database.ps1"
$script:DatabaseLoggingEnabled = $false
$script:NextDatabaseRetryUtc = [DateTime]::MinValue
$DatabaseRetrySeconds = 60

# Allow the retry interval to be configured externally without ever making
# the watchdog dependent on a missing configuration property.
try {
    if (Test-Path -LiteralPath $DatabaseConfigPath -PathType Leaf) {
        $dbConfig = Get-Content -LiteralPath $DatabaseConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ($dbConfig.PSObject.Properties.Name -contains 'DatabaseRetrySeconds') {
            $configuredRetry = [int]$dbConfig.DatabaseRetrySeconds
            if ($configuredRetry -gt 0) { $DatabaseRetrySeconds = $configuredRetry }
        }
        if ($dbConfig.PSObject.Properties.Name -contains 'WatchdogHeartbeatMinutes') {
            $configuredHeartbeat = [int]$dbConfig.WatchdogHeartbeatMinutes
            if ($configuredHeartbeat -gt 0) { $HeartbeatMinutes = $configuredHeartbeat }
        }
    }
} catch {
    $DatabaseRetrySeconds = 60
}

if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}

# Load the database module before the first structured watchdog event.
if (Test-Path -LiteralPath $DatabaseModulePath -PathType Leaf) {
    try {
        . $DatabaseModulePath
        try {
            $script:DatabaseLoggingEnabled = Initialize-Database -ConfigPath $DatabaseConfigPath
            if ($script:DatabaseLoggingEnabled) {
                Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Watchdog database initialization succeeded."
            }
            else {
                Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Watchdog database initialization returned false. Check Enabled and database.json."
            }
        }
        catch {
            $script:DatabaseLoggingEnabled = $false
            Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] Watchdog database initialization failed: {0}" -f $_.Exception.Message)
            $script:NextDatabaseRetryUtc = (Get-Date).ToUniversalTime().AddSeconds($DatabaseRetrySeconds)
        }
    }
    catch {
        $script:DatabaseLoggingEnabled = $false
        Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] Could not load Database.ps1: {0}" -f $_.Exception.Message)
        $script:NextDatabaseRetryUtc = (Get-Date).ToUniversalTime().AddSeconds($DatabaseRetrySeconds)
    }
}

function Get-WatchdogLogFile {
    Join-Path $LogDir ("watchdog_{0}.log" -f (Get-Date -Format "yyyyMMdd"))
}

function Invoke-WatchdogLogCleanup {
    try {
        Get-ChildItem -Path $LogDir -Filter "*.log" -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    catch { }

    $script:LastCleanupCheck = Get-Date
}

function Enable-DatabaseLoggingIfAvailable {
    $nowUtc = (Get-Date).ToUniversalTime()

    if ($script:DatabaseLoggingEnabled) {
        return $true
    }

    if ($nowUtc -lt $script:NextDatabaseRetryUtc) {
        return $false
    }

    if (-not (Test-Path -LiteralPath $DatabaseModulePath -PathType Leaf)) {
        return $false
    }

    try {
        $script:DatabaseLoggingEnabled = Initialize-Database -ConfigPath $DatabaseConfigPath
        if ($script:DatabaseLoggingEnabled) {
            $script:NextDatabaseRetryUtc = [DateTime]::MinValue
            return $true
        }
    }
    catch { }

    $script:DatabaseLoggingEnabled = $false
    $script:NextDatabaseRetryUtc = $nowUtc.AddSeconds($DatabaseRetrySeconds)
    return $false
}

function Write-WatchdogLog {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message,

        [ValidateSet("INFO", "WARN", "ERROR", "DEBUG")]
        [string]$Level = "INFO",

        [ValidateSet("UP", "DOWN", "STARTING", "RESTARTING", "UNKNOWN")]
        [string]$ServiceStatus = "UNKNOWN",

        [bool]$RestartAttempted = $false,

        [ValidateSet("NOT_REQUIRED", "START_COMMAND_SENT", "RESTART_CONFIRMED", "RESTART_FAILED", "UNKNOWN")]
        [string]$RestartResult = "NOT_REQUIRED"
    )

    $logTimestamp = Get-Date
    $line = "[{0}] [{1}] [Status:{2}] [RestartAttempted:{3}] [RestartResult:{4}] {5}" -f `
        $logTimestamp.ToString("yyyy-MM-dd HH:mm:ss"),
        $Level,
        $ServiceStatus,
        $RestartAttempted,
        $RestartResult,
        $Message

    # Local file is intentionally always written. It is the diagnostic fallback
    # when SQL Server is down and also protects the watchdog from circular logging.
    try {
        Add-Content -Path (Get-WatchdogLogFile) -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch { }

    Microsoft.PowerShell.Utility\Write-Host $line

    # Primary persistence: SQL Server. Never allow a DB failure to stop the watchdog.
    if (Enable-DatabaseLoggingIfAvailable) {
        $saved = Write-WatchdogLogToDatabase `
            -LogTimestamp $logTimestamp `
            -LogLevel $Level `
            -ServiceName $ServiceName `
            -ServiceStatus $ServiceStatus `
            -RestartAttempted $RestartAttempted `
            -RestartResult $RestartResult `
            -PortNumber $PortToCheck `
            -Message $Message

        if (-not $saved) {
            $script:DatabaseLoggingEnabled = $false
            $script:NextDatabaseRetryUtc = (Get-Date).ToUniversalTime().AddSeconds($DatabaseRetrySeconds)

            $databaseError = $null
            if (Get-Variable -Name LastDatabaseError -Scope Script -ErrorAction SilentlyContinue) {
                $databaseError = $script:LastDatabaseError
            }
            if ([string]::IsNullOrWhiteSpace([string]$databaseError)) {
                $databaseError = 'Unknown database logging error.'
            }

            try {
                Add-Content -Path (Get-WatchdogLogFile) -Value ("[{0}] [ERROR] [Database] SQL Server watchdog log insert failed: {1}. Local fallback remains active." -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $databaseError) -Encoding UTF8 -ErrorAction SilentlyContinue
            }
            catch { }
        }
    }

    if (((Get-Date) - $script:LastCleanupCheck).TotalHours -ge 1) {
        Invoke-WatchdogLogCleanup
    }
}

function Test-AppRunning {
    param([int]$Port)

    $procRunning = $false
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            if ($p.CommandLine -and ($p.CommandLine -match [regex]::Escape("main.ps1"))) {
                $procRunning = $true
                break
            }
        }
    }
    catch {
        Write-WatchdogLog -Level "WARN" -ServiceStatus "UNKNOWN" -Message "Could not query process list: $_"
    }

    $portOpen = $false
    try {
        $test = Test-NetConnection -ComputerName "127.0.0.1" -Port $Port -WarningAction SilentlyContinue -InformationLevel Quiet -ErrorAction SilentlyContinue
        $portOpen = [bool]$test
    }
    catch {
        $portOpen = $false
    }

    return ($procRunning -and $portOpen)
}

function Start-App {
    Write-WatchdogLog `
        -Level "WARN" `
        -ServiceStatus "RESTARTING" `
        -RestartAttempted $true `
        -RestartResult "START_COMMAND_SENT" `
        -Message "Starting application: $MainScript"

    try {
        Start-Process -FilePath "powershell.exe" `
            -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$MainScript`"") `
            -WindowStyle Hidden `
            -ErrorAction Stop

        Write-WatchdogLog `
            -Level "INFO" `
            -ServiceStatus "STARTING" `
            -RestartAttempted $true `
            -RestartResult "START_COMMAND_SENT" `
            -Message "Start-Process issued successfully for main.ps1"
    }
    catch {
        Write-WatchdogLog `
            -Level "ERROR" `
            -ServiceStatus "DOWN" `
            -RestartAttempted $true `
            -RestartResult "RESTART_FAILED" `
            -Message "Failed to start application: $_"
    }
}

# ---------------- Main watchdog loop ----------------

$script:LastHealthState = 'UNKNOWN'
$script:LastHeartbeat = Get-Date

Invoke-WatchdogLogCleanup

if ($script:DatabaseLoggingEnabled) {
    Write-WatchdogLog -Level "INFO" -ServiceStatus "STARTING" -Message "===== Watchdog started. SQL Server logging is ENABLED. Monitoring port $PortToCheck every $IntervalSeconds sec ====="
}
else {
    Write-WatchdogLog -Level "WARN" -ServiceStatus "STARTING" -Message "===== Watchdog started. SQL Server logging is currently unavailable/disabled; local file fallback is active. Monitoring port $PortToCheck every $IntervalSeconds sec ====="
}

if (-not (Test-AppRunning -Port $PortToCheck)) {
    Write-WatchdogLog `
        -Level "WARN" `
        -ServiceStatus "DOWN" `
        -RestartAttempted $true `
        -RestartResult "START_COMMAND_SENT" `
        -Message "App not detected at watchdog startup. Launching it now."
    Start-App
}
else {
    Write-WatchdogLog -Level "INFO" -ServiceStatus "UP" -Message "App already running at watchdog startup."
    $script:LastHealthState = 'UP'
}

while ($true) {

    Start-Sleep -Seconds $IntervalSeconds

    try {
        if (Test-AppRunning -Port $PortToCheck) {
            # Healthy: log only on a state change or once per heartbeat interval,
            # not every 30 seconds (that was ~2,900 rows per day per table).
            $now = Get-Date
            if ($script:LastHealthState -ne 'UP' -or (($now - $script:LastHeartbeat).TotalMinutes -ge $HeartbeatMinutes)) {
                Write-WatchdogLog -Level "INFO" -ServiceStatus "UP" -Message "Health check OK - app is running on port $PortToCheck."
                $script:LastHeartbeat = $now
            }
            $script:LastHealthState = 'UP'
        }
        else {
            $script:LastHealthState = 'DOWN'
            Write-WatchdogLog `
                -Level "ERROR" `
                -ServiceStatus "DOWN" `
                -RestartAttempted $true `
                -RestartResult "START_COMMAND_SENT" `
                -Message "Health check FAILED - app is not responding. Restarting..."

            Start-App

            Start-Sleep -Seconds 5
            if (Test-AppRunning -Port $PortToCheck) {
                Write-WatchdogLog `
                    -Level "INFO" `
                    -ServiceStatus "UP" `
                    -RestartAttempted $true `
                    -RestartResult "RESTART_CONFIRMED" `
                    -Message "Restart confirmed - app is back up."
                $script:LastHealthState = 'UP'
                $script:LastHeartbeat = Get-Date
            }
            else {
                Write-WatchdogLog `
                    -Level "ERROR" `
                    -ServiceStatus "DOWN" `
                    -RestartAttempted $true `
                    -RestartResult "RESTART_FAILED" `
                    -Message "Restart attempted but app still not responding. Will retry on next cycle."
            }
        }
    }
    catch {
        Write-WatchdogLog `
            -Level "ERROR" `
            -ServiceStatus "UNKNOWN" `
            -RestartAttempted $false `
            -RestartResult "UNKNOWN" `
            -Message "Unexpected watchdog error: $_"
    }
}
