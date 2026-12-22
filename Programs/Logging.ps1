# ============================================================
# Logging.ps1 - Central Application Logging
#
# Destinations (every log line goes to ALL of these):
#   1. SQL Server dbo.ApplicationLogs
#   2. SQL Server dbo.WatchdogLogs
#   3. logs\app_yyyyMMdd.log (local fallback / diagnostics)
# Before any database INSERT the payload is printed to the console.
#
# Application DB schema:
#   ApplicationLogId, LogTimestamp, LogLevel, ProcessId, ThreadId,
#   RequestMethod, Endpoint, JobId, ServerName, SessionId,
#   ReportFileName, ReportPath, ContentLength, SuccessFlag,
#   ErrorMessage, Message
#
# Database connection details are externalized in ..\Config\database.json.
# ============================================================

Set-StrictMode -Version 2.0

$script:LogDir               = Join-Path $PSScriptRoot "logs"
$script:LogRetentionDays     = 15
$script:LogMutexName         = "Global\InSpecPortal_LogFile_Mutex"
$script:LogContext           = @{}
$script:DatabaseConfigPath   = Join-Path (Split-Path -Parent $PSScriptRoot) "Config\database.json"
$script:DatabaseLoggingEnabled = $false
$script:NextDatabaseRetryUtc  = [DateTime]::MinValue
$script:DatabaseRetrySeconds  = 60
$script:DatabaseDebugInitReported = $false

# Load the SQL Server module at SCRIPT level. It must NOT be dot-sourced from
# inside a function: functions defined that way live only in that function's
# scope and vanish when it returns, which previously made every database
# INSERT fail silently ('Write-ApplicationLogToDatabase' not recognized).
$script:DatabaseModulePath = Join-Path $PSScriptRoot "Database.ps1"
if (Test-Path -LiteralPath $script:DatabaseModulePath -PathType Leaf) {
    . $script:DatabaseModulePath
}
else {
    Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Database.ps1 not found at $script:DatabaseModulePath; database logging is unavailable."
}

function Get-EffectiveDatabaseConfigPath {
    # Safe under StrictMode: the global may not exist yet (Initialize-Logging
    # runs before main.ps1 defines it) and is injected into runspaces.
    $g = Get-Variable -Name DatabaseConfigPath -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if (-not [string]::IsNullOrWhiteSpace([string]$g)) { return [string]$g }
    return [string]$script:DatabaseConfigPath
}

function Set-LogContext {
    param(
        [string]$RequestMethod = $null,
        [string]$Endpoint = $null,
        [string]$JobId = $null,
        [string]$ServerName = $null,
        [string]$SessionId = $null,
        [string]$UserName = $null,
        [string]$ReportFileName = $null,
        [string]$ReportPath = $null,
        [long]$ContentLength = 0,
        [Nullable[bool]]$SuccessFlag = $null,
        [string]$ErrorMessage = $null
    )

    $script:LogContext = @{
        RequestMethod   = $RequestMethod
        Endpoint        = $Endpoint
        JobId           = $JobId
        ServerName      = $ServerName
        SessionId       = $SessionId
        UserName        = $UserName
        ReportFileName  = $ReportFileName
        ReportPath      = $ReportPath
        ContentLength   = $ContentLength
        SuccessFlag     = $SuccessFlag
        ErrorMessage    = $ErrorMessage
    }
}

function Update-LogContext {
    param(
        [string]$RequestMethod = $null,
        [string]$Endpoint = $null,
        [string]$JobId = $null,
        [string]$ServerName = $null,
        [string]$SessionId = $null,
        [string]$UserName = $null,
        [string]$ReportFileName = $null,
        [string]$ReportPath = $null,
        [long]$ContentLength = $null,
        [Nullable[bool]]$SuccessFlag = $null,
        [string]$ErrorMessage = $null
    )

    if ($PSBoundParameters.ContainsKey('RequestMethod')) { $script:LogContext.RequestMethod = $RequestMethod }
    if ($PSBoundParameters.ContainsKey('Endpoint')) { $script:LogContext.Endpoint = $Endpoint }
    if ($PSBoundParameters.ContainsKey('JobId')) { $script:LogContext.JobId = $JobId }
    if ($PSBoundParameters.ContainsKey('ServerName')) { $script:LogContext.ServerName = $ServerName }
    if ($PSBoundParameters.ContainsKey('SessionId')) { $script:LogContext.SessionId = $SessionId }
    if ($PSBoundParameters.ContainsKey('UserName')) { $script:LogContext.UserName = $UserName }
    if ($PSBoundParameters.ContainsKey('ReportFileName')) { $script:LogContext.ReportFileName = $ReportFileName }
    if ($PSBoundParameters.ContainsKey('ReportPath')) { $script:LogContext.ReportPath = $ReportPath }
    if ($PSBoundParameters.ContainsKey('ContentLength')) { $script:LogContext.ContentLength = $ContentLength }
    if ($PSBoundParameters.ContainsKey('SuccessFlag')) { $script:LogContext.SuccessFlag = $SuccessFlag }
    if ($PSBoundParameters.ContainsKey('ErrorMessage')) { $script:LogContext.ErrorMessage = $ErrorMessage }
}

function Clear-LogContext {
    $script:LogContext = @{}
}

function Invoke-LogCleanup {
    param(
        [string]$LogDirectory = $script:LogDir,
        [int]$RetentionDays = $script:LogRetentionDays
    )

    try {
        Get-ChildItem -Path $LogDirectory -Filter "*.log" -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$RetentionDays) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    catch { }
}

function Initialize-Logging {
    param(
        [string]$LogDirectory = $script:LogDir,
        [int]$RetentionDays = $script:LogRetentionDays
    )

    $script:LogDir = $LogDirectory
    $script:LogRetentionDays = $RetentionDays

    # Read the retry interval from the external database configuration when
    # available. Keep a safe default so logging itself can never fail because
    # the database configuration is missing or malformed.
    try {
        if (Test-Path -LiteralPath $script:DatabaseConfigPath -PathType Leaf) {
            $dbConfig = Get-Content -LiteralPath $script:DatabaseConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($dbConfig.PSObject.Properties.Name -contains 'DatabaseRetrySeconds') {
                $retry = [int]$dbConfig.DatabaseRetrySeconds
                if ($retry -gt 0) { $script:DatabaseRetrySeconds = $retry }
            }
        }
    } catch {
        $script:DatabaseRetrySeconds = 60
    }

    if (-not (Test-Path $script:LogDir)) {
        New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
    }

    Invoke-LogCleanup -LogDirectory $script:LogDir -RetentionDays $script:LogRetentionDays
    Clear-LogContext
    Write-Log -Level "INFO" -Message "===== Logging initialized. DB logging is configured as primary with local file fallback. Log dir: $script:LogDir ====="
}

function Initialize-ApplicationDatabaseIfAvailable {
    $nowUtc = (Get-Date).ToUniversalTime()

    if ($script:DatabaseLoggingEnabled) {
        return $true
    }

    $configPath = Get-EffectiveDatabaseConfigPath

    if (-not $script:DatabaseDebugInitReported) {
        Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] Checking database logging. ConfigPath={0}" -f $configPath)
        $script:DatabaseDebugInitReported = $true
    }

    if ($nowUtc -lt $script:NextDatabaseRetryUtc) {
        return $false
    }

    try {
        if (Get-Command Initialize-Database -ErrorAction SilentlyContinue) {
            $script:DatabaseLoggingEnabled = [bool](Initialize-Database -ConfigPath $configPath)
        }
        else {
            Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Initialize-Database function was not found in this runspace."
        }

        if ($script:DatabaseLoggingEnabled) {
            Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Database initialization succeeded; every log is inserted into dbo.ApplicationLogs and dbo.WatchdogLogs, and each INSERT payload is printed here first."
            $script:NextDatabaseRetryUtc = [DateTime]::MinValue
            return $true
        }
        else {
            $cfg = $null
            try { if (Test-Path -LiteralPath $configPath) { $cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json } } catch { }
            if ($cfg -and -not [bool]$cfg.Enabled) {
                Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Database logging is disabled in database.json (Enabled=false)."
            }
            else {
                Microsoft.PowerShell.Utility\Write-Host "[DB-DEBUG] Initialize-Database returned false; application logs are using local-file fallback."
            }
        }
    }
    catch {
        Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] Database initialization failed: {0}" -f $_.Exception.Message)
    }

    $script:DatabaseLoggingEnabled = $false
    $script:NextDatabaseRetryUtc = $nowUtc.AddSeconds($script:DatabaseRetrySeconds)
    return $false
}

function Write-Log {
    param(
        [Parameter(Position = 0)]
        [string]$Message,

        [ValidateSet("INFO", "WARN", "ERROR", "DEBUG")]
        [string]$Level = "INFO",

        [string]$RequestMethod = $null,
        [string]$Endpoint = $null,
        [string]$JobId = $null,
        [string]$ServerName = $null,
        [string]$SessionId = $null,
        [string]$UserName = $null,
        [string]$ReportFileName = $null,
        [string]$ReportPath = $null,
        [long]$ContentLength = $null,
        [Nullable[bool]]$SuccessFlag = $null,
        [string]$ErrorMessage = $null,

        [string]$LogDirectory = $(if ($script:LogDir) { $script:LogDir } elseif ($Global:AppLogDir) { $Global:AppLogDir } else { Join-Path $PSScriptRoot "logs" })
    )

    $timestamp = Get-Date
    $threadId = [System.Threading.Thread]::CurrentThread.ManagedThreadId

    # Explicit arguments override the current request/job context. This keeps
    # existing Write-Host/Write-Error calls useful without changing every call site.
    $ctx = $script:LogContext
    $effectiveRequestMethod = if ($PSBoundParameters.ContainsKey('RequestMethod')) { $RequestMethod } else { $ctx['RequestMethod'] }
    $effectiveEndpoint = if ($PSBoundParameters.ContainsKey('Endpoint')) { $Endpoint } else { $ctx['Endpoint'] }
    $effectiveJobId = if ($PSBoundParameters.ContainsKey('JobId')) { $JobId } else { $ctx['JobId'] }
    $effectiveServerName = if ($PSBoundParameters.ContainsKey('ServerName')) { $ServerName } else { $ctx['ServerName'] }
    $effectiveSessionId = if ($PSBoundParameters.ContainsKey('SessionId')) { $SessionId } else { $ctx['SessionId'] }
    $effectiveUserName = if ($PSBoundParameters.ContainsKey('UserName')) { $UserName } else { $ctx['UserName'] }
    $effectiveReportFileName = if ($PSBoundParameters.ContainsKey('ReportFileName')) { $ReportFileName } else { $ctx['ReportFileName'] }
    $effectiveReportPath = if ($PSBoundParameters.ContainsKey('ReportPath')) { $ReportPath } else { $ctx['ReportPath'] }
    $effectiveContentLength = if ($PSBoundParameters.ContainsKey('ContentLength')) { $ContentLength } else { $ctx['ContentLength'] }
    $effectiveSuccessFlag = if ($PSBoundParameters.ContainsKey('SuccessFlag')) { $SuccessFlag } else { $ctx['SuccessFlag'] }
    $effectiveErrorMessage = if ($PSBoundParameters.ContainsKey('ErrorMessage')) { $ErrorMessage } else { $ctx['ErrorMessage'] }

    if ($null -eq $effectiveContentLength) { $effectiveContentLength = 0 }
    if ($Level -eq 'ERROR' -and [string]::IsNullOrWhiteSpace([string]$effectiveErrorMessage)) {
        $effectiveErrorMessage = $Message
    }

    if (-not (Test-Path $LogDirectory)) {
        try { New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null } catch { }
    }

    $logFile = Join-Path $LogDirectory ("app_{0}.log" -f $timestamp.ToString("yyyyMMdd"))
    $line = "[{0}] [{1}] [PID:{2}] [Thread:{3}] {4}" -f `
        $timestamp.ToString("yyyy-MM-dd HH:mm:ss.fff"),
        $Level,
        $PID,
        $threadId,
        $Message

    # Local fallback is always written first. If SQL Server is unavailable, the
    # application still has a complete diagnostic trail.
    $mutexName = if ($script:LogMutexName) { $script:LogMutexName } else { "Global\InSpecPortal_LogFile_Mutex" }
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    $acquired = $false
    try {
        try { $acquired = $mutex.WaitOne(5000) }
        catch [System.Threading.AbandonedMutexException] { $acquired = $true }  # a killed process left it locked; we now own it
        Add-Content -Path $logFile -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        Microsoft.PowerShell.Utility\Write-Host "LOGGING ERROR: could not write to $logFile : $_"
    }
    finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }

    # SQL Server is the primary persistent store when enabled. DB failures never
    # bubble back into the business request and never recurse through logging.
    $storeInDatabase = $false
    if (Initialize-ApplicationDatabaseIfAvailable) {
        $storeInDatabase = $true
        try { $storeInDatabase = [bool](Test-ShouldWriteLogToDatabase -Level $Level -Message $Message -Endpoint ([string]$effectiveEndpoint)) } catch { $storeInDatabase = $true }
    }

    if ($storeInDatabase) {
        try {
            $dbMessage = Limit-DatabaseText -Text $Message
            $dbErrorMessage = Limit-DatabaseText -Text ([string]$effectiveErrorMessage)
            $saved = Write-ApplicationLogToDatabase `
                -LogTimestamp $timestamp `
                -LogLevel $Level `
                -ProcessId $PID `
                -ThreadId $threadId `
                -RequestMethod $effectiveRequestMethod `
                -Endpoint $effectiveEndpoint `
                -JobId $effectiveJobId `
                -ServerName $effectiveServerName `
                -SessionId $effectiveSessionId `
                -UserName $effectiveUserName `
                -ReportFileName $effectiveReportFileName `
                -ReportPath $effectiveReportPath `
                -ContentLength ([long]$effectiveContentLength) `
                -SuccessFlag $effectiveSuccessFlag `
                -ErrorMessage $dbErrorMessage `
                -Message $dbMessage

            if (-not $saved) {
                $script:DatabaseLoggingEnabled = $false
                $script:NextDatabaseRetryUtc = (Get-Date).ToUniversalTime().AddSeconds($script:DatabaseRetrySeconds)
                Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] Database insert did not succeed; using local file only. Retrying in {0}s." -f $script:DatabaseRetrySeconds)
            }
        }
        catch {
            $script:DatabaseLoggingEnabled = $false
            $script:NextDatabaseRetryUtc = (Get-Date).ToUniversalTime().AddSeconds($script:DatabaseRetrySeconds)
            Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] Application log INSERT failed: {0}" -f $_.Exception.Message)
            try {
                Add-Content -Path $logFile -Value ("[{0}] [ERROR] [Database] Application log INSERT failed: {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"), $_.Exception.Message) -Encoding UTF8 -ErrorAction SilentlyContinue
            } catch { }
        }
    }
}

# ----------------------------------------------------------------
# Transparent overrides. Existing Write-Host / Write-Error calls in
# main.ps1 are mirrored to both the local application log and SQL Server.
# ----------------------------------------------------------------

function global:Write-Host {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, ValueFromPipeline = $true, ValueFromRemainingArguments = $true)]
        [object[]]$Object,
        [switch]$NoNewline,
        [object]$Separator = " ",
        [object]$ForegroundColor,
        [object]$BackgroundColor
    )

    process {
        $text = ($Object | ForEach-Object { $_ }) -join ([string]$Separator)

        # Level guess. Very long text (for example a whole scan output) is never
        # treated as an error just because it contains the word 'failed'.
        $level = "INFO"
        if ($text.Length -le 1000) {
            if ($text -match "(?i)\b(fail|failed|failure|error|exception)\b") { $level = "ERROR" }
            elseif ($text -match "(?i)\bwarn(ing)?\b") { $level = "WARN" }
        }

        # 1) Show the message on the console first ...
        $params = @{}
        if ($PSBoundParameters.ContainsKey('NoNewline')) { $params['NoNewline'] = $NoNewline }
        if ($PSBoundParameters.ContainsKey('Separator')) { $params['Separator'] = $Separator }
        if ($PSBoundParameters.ContainsKey('ForegroundColor')) { $params['ForegroundColor'] = $ForegroundColor }
        if ($PSBoundParameters.ContainsKey('BackgroundColor')) { $params['BackgroundColor'] = $BackgroundColor }

        Microsoft.PowerShell.Utility\Write-Host -Object $text @params

        # 2) ... then log it (prints the DB payload, then inserts). Logging must
        #    never break the application, so any error is swallowed here.
        try { Write-Log -Level $level -Message $text } catch { }
    }
}

function global:Write-Error {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0, ValueFromPipeline = $true, ValueFromRemainingArguments = $true)]
        [object]$Message
    )

    process {
        $text = [string]$Message
        try { Write-Log -Level "ERROR" -ErrorMessage $text -Message $text } catch { }
        Microsoft.PowerShell.Utility\Write-Error -Message $text
    }
}
