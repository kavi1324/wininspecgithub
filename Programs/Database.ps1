# ============================================================
# Database.ps1 - Microsoft SQL Server persistence module
#
# EVERY log line (application logs AND watchdog logs) is written to
# TWO tables:
#   1. dbo.ApplicationLogs
#   2. dbo.WatchdogLogs
# Application logs fill the WatchdogLogs columns like this:
#   ServiceName=PortalServiceName (default InSpecPortal), ServiceStatus=RUNNING,
#   RestartAttempted=0, RestartResult=NONE, PortNumber=PortalPort (default 5000).
# Watchdog logs fill the ApplicationLogs columns like this:
#   ProcessId/ThreadId of the watchdog, Message prefixed with "[Watchdog] ".
#
# CONSOLE DEBUG: before ANY row is sent to SQL Server, the exact
# payload is printed to the console as "[DB-DEBUG] INSERT payload ...".
# After the insert, the result is printed as "[DB-DEBUG] INSERT result ..."
# or "[DB-DEBUG] INSERT FAILED ...".
#
# Uses System.Data.SqlClient (built into Windows PowerShell/.NET
# Framework) - no MySQL DLL or third-party DLL is required.
# Settings are read from Config\database.json.
#
# IMPORTANT: this file must be dot-sourced at SCRIPT level (not from
# inside a function), otherwise the functions disappear when that
# function returns. Logging.ps1 and main.ps1 do this correctly.
# ============================================================

Set-StrictMode -Version 2.0

$script:DatabaseConfig = $null
$script:DatabaseInitialized = $false
$script:LastDatabaseError = $null

function Get-DatabaseConfig {
    param(
        [string]$ConfigPath = $(Join-Path (Split-Path -Parent $PSScriptRoot) 'Config\database.json')
    )

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "Database configuration file was not found: $ConfigPath"
    }

    try {
        $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 -ErrorAction Stop
        $config = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Failed to read database configuration '$ConfigPath': $($_.Exception.Message)"
    }

    if (-not ($config.PSObject.Properties.Name -contains 'Enabled')) {
        $config | Add-Member -NotePropertyName Enabled -NotePropertyValue $false
    }

    if (-not [bool]$config.Enabled) {
        return $config
    }

    foreach ($property in @('Server','Port','DatabaseName')) {
        if (-not ($config.PSObject.Properties.Name -contains $property) -or [string]::IsNullOrWhiteSpace([string]$config.$property)) {
            throw "Database configuration property '$property' is required when database logging is enabled."
        }
    }

    $integrated = $false
    if ($config.PSObject.Properties.Name -contains 'IntegratedSecurity') {
        $integrated = [bool]$config.IntegratedSecurity
    }

    if (-not $integrated) {
        foreach ($property in @('Username','Password')) {
            if (-not ($config.PSObject.Properties.Name -contains $property) -or [string]::IsNullOrWhiteSpace([string]$config.$property)) {
                throw "Database configuration property '$property' is required when IntegratedSecurity is false."
            }
        }
    }

    $port = 0
    try { $port = [int]$config.Port } catch { throw "Database configuration 'Port' must be a valid integer." }
    if ($port -lt 0 -or $port -gt 65535) { throw "Database configuration 'Port' must be between 0 and 65535." }

    return $config
}

function Get-DatabaseSetting {
    # Reads an OPTIONAL setting from database.json, returning $Default when
    # the property is missing or blank. Safe under Set-StrictMode.
    param(
        [Parameter(Mandatory=$true)][string]$Name,
        $Default = $null
    )

    if ($script:DatabaseConfig -and ($script:DatabaseConfig.PSObject.Properties.Name -contains $Name)) {
        $value = $script:DatabaseConfig.$Name
        if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value)) {
            return $value
        }
    }
    return $Default
}

function Get-SqlServerDataSource {
    param([Parameter(Mandatory=$true)]$Config)

    $server = [string]$Config.Server
    $port = [int]$Config.Port

    # Allow Server to already contain an instance name or explicit port.
    if ($server -match '\\' -or $server -match ',\s*\d+$') {
        return $server
    }

    if ($port -gt 0) {
        return "{0},{1}" -f $server, $port
    }

    return $server
}

function Get-SqlConnectionString {
    param([Parameter(Mandatory=$true)]$Config)

    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder["Data Source"] = Get-SqlServerDataSource -Config $Config
    $builder["Initial Catalog"] = [string]$Config.DatabaseName
    $builder["Connect Timeout"] = if ($Config.PSObject.Properties.Name -contains 'ConnectionTimeout') { [int]$Config.ConnectionTimeout } else { 10 }

    if ([int]$builder["Connect Timeout"] -lt 0) {
        $builder["Connect Timeout"] = 10
    }

    $integrated = $false
    if ($Config.PSObject.Properties.Name -contains 'IntegratedSecurity') {
        $integrated = [bool]$Config.IntegratedSecurity
    }

    if ($integrated) {
        $builder["Integrated Security"] = "SSPI"
    }
    else {
        $builder["Integrated Security"] = $false
        $builder["User ID"] = [string]$Config.Username
        $builder["Password"] = [string]$Config.Password
    }

    if ($Config.PSObject.Properties.Name -contains 'Encrypt') {
        $builder["Encrypt"] = [bool]$Config.Encrypt
    }
    if ($Config.PSObject.Properties.Name -contains 'TrustServerCertificate') {
        $builder["TrustServerCertificate"] = [bool]$Config.TrustServerCertificate
    }

    return $builder.ConnectionString
}

function Initialize-Database {
    param(
        [string]$ConfigPath = $(Join-Path (Split-Path -Parent $PSScriptRoot) 'Config\database.json')
    )

    try {
        $script:DatabaseConfig = Get-DatabaseConfig -ConfigPath $ConfigPath

        if (-not [bool]$script:DatabaseConfig.Enabled) {
            $script:DatabaseInitialized = $false
            $script:LastDatabaseError = $null
            return $false
        }

        $connection = New-Object System.Data.SqlClient.SqlConnection (Get-SqlConnectionString -Config $script:DatabaseConfig)
        try {
            $connection.Open()
            $script:DatabaseInitialized = ($connection.State -eq [System.Data.ConnectionState]::Open)
            $script:LastDatabaseError = $null
            return $script:DatabaseInitialized
        }
        finally {
            if ($connection) { $connection.Dispose() }
        }
    }
    catch {
        $script:DatabaseInitialized = $false
        $script:LastDatabaseError = $_.Exception.Message
        Write-DatabaseErrorToFile -Text ("Initialize-Database FAILED (running as {0}): {1}" -f (Get-CurrentWindowsIdentityName), $_.Exception.Message)
        throw
    }
}

function New-SqlParameter {
    param(
        [Parameter(Mandatory=$true)]$Command,
        [Parameter(Mandatory=$true)][string]$Name,
        [Parameter(Mandatory=$true)][System.Data.SqlDbType]$Type,
        [int]$Size = 0
    )

    if ($Size -ne 0) {
        return $Command.Parameters.Add($Name, $Type, $Size)
    }
    return $Command.Parameters.Add($Name, $Type)
}

function Set-SqlParameterValue {
    param(
        [Parameter(Mandatory=$true)]$Parameter,
        $Value
    )

    if ($null -eq $Value) {
        $Parameter.Value = [DBNull]::Value
    }
    else {
        $Parameter.Value = $Value
    }
}

function ConvertTo-NullIfEmpty {
    # PowerShell turns $null into '' for [string] parameters. Optional text
    # columns should be stored as SQL NULL, not as an empty string.
    param($Value)

    if ($null -eq $Value) { return $null }
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    return [string]$Value
}

function Write-DatabasePayloadToConsole {
    # Prints the payload that is ABOUT TO BE sent to SQL Server.
    # The built-in cmdlet is called explicitly: Logging.ps1 overrides
    # global:Write-Host to mirror output into the database, and calling that
    # override from here would recursively create more database logs.
    param(
        [Parameter(Mandatory=$true)][string]$TableName,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$Payload
    )

    $consoleDebug = $true
    try { $consoleDebug = [bool](Get-DatabaseSetting -Name 'DatabaseConsoleDebug' -Default $true) } catch { $consoleDebug = $true }
    if (-not $consoleDebug) { return }

    $json = $Payload | ConvertTo-Json -Depth 6 -Compress

    $maxChars = 4000
    try { $maxChars = [int](Get-DatabaseSetting -Name 'DatabaseConsoleMaxChars' -Default 4000) } catch { $maxChars = 4000 }
    if ($maxChars -gt 0 -and $json.Length -gt $maxChars) {
        $json = $json.Substring(0, $maxChars) + (" ...[console output truncated, {0} chars total; the full payload is still inserted]" -f $json.Length)
    }

    Microsoft.PowerShell.Utility\Write-Host ("[DB-DEBUG] INSERT payload for {0}: {1}" -f $TableName, $json)
}

function Get-DatabaseErrorLogFile {
    # Failures must be visible when the app runs hidden (Task Scheduler / SYSTEM),
    # where console output is not seen. They are appended to
    # logs\database_errors_yyyyMMdd.log next to the other log files.
    $dir = $null
    try { $dir = Get-Variable -Name AppLogDir -Scope Global -ValueOnly -ErrorAction SilentlyContinue } catch { }
    if ([string]::IsNullOrWhiteSpace([string]$dir)) {
        try { $dir = Get-Variable -Name LogDir -Scope Script -ValueOnly -ErrorAction SilentlyContinue } catch { }
    }
    if ([string]::IsNullOrWhiteSpace([string]$dir)) { $dir = $env:TEMP }
    if (-not (Test-Path -LiteralPath $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { }
    }
    return (Join-Path $dir ("database_errors_{0}.log" -f (Get-Date -Format 'yyyyMMdd')))
}

function Get-CurrentWindowsIdentityName {
    try { return [System.Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { return 'unknown' }
}

function Write-DatabaseErrorToFile {
    param([Parameter(Mandatory=$true)][string]$Text)
    try {
        $line = "{0} [PID {1}] [{2}] {3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $PID, (Get-CurrentWindowsIdentityName), $Text
        Add-Content -LiteralPath (Get-DatabaseErrorLogFile) -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch { }
}

function Write-DatabaseDebugLine {
    param([Parameter(Mandatory=$true)][string]$Text)
    Microsoft.PowerShell.Utility\Write-Host $Text
    if ($Text -match 'FAILED') { Write-DatabaseErrorToFile -Text $Text }
}

function Get-DatabaseCommandTimeout {
    $timeout = 10
    try { $timeout = [int](Get-DatabaseSetting -Name 'CommandTimeout' -Default 10) } catch { $timeout = 10 }
    return $timeout
}

function Invoke-DatabaseInsert {
    # Runs ONE parameterised INSERT on an already-open connection.
    # $Parameters is an array of hashtables: @{ Name; Type; Size; Value }.
    # Prints the result (or the failure) to the console. Never throws.
    param(
        [Parameter(Mandatory=$true)]$Connection,
        [Parameter(Mandatory=$true)][string]$TableName,
        [Parameter(Mandatory=$true)][string]$CommandText,
        [Parameter(Mandatory=$true)][object[]]$Parameters
    )

    $command = $null
    try {
        $command = $Connection.CreateCommand()
        $command.CommandTimeout = Get-DatabaseCommandTimeout
        $command.CommandText = $CommandText

        foreach ($p in $Parameters) {
            $size = 0
            if ($p.ContainsKey('Size')) { $size = [int]$p['Size'] }
            $sqlParameter = New-SqlParameter -Command $command -Name ([string]$p['Name']) -Type $p['Type'] -Size $size
            Set-SqlParameterValue -Parameter $sqlParameter -Value $p['Value']
        }

        $rowsAffected = $command.ExecuteNonQuery()
        Write-DatabaseDebugLine ("[DB-DEBUG] INSERT result for {0}: RowsAffected={1}" -f $TableName, $rowsAffected)
        return ($rowsAffected -gt 0)
    }
    catch {
        $script:LastDatabaseError = $_.Exception.Message
        Write-DatabaseDebugLine ("[DB-DEBUG] INSERT FAILED for {0}: {1}" -f $TableName, $_.Exception.Message)
        return $false
    }
    finally {
        if ($command) { $command.Dispose() }
    }
}

function Limit-DatabaseText {
    # Caps very long text (for example a whole InSpec scan output written as ONE
    # log message) before it is printed/inserted. 0 = unlimited.
    param([AllowNull()][string]$Text)

    if ($null -eq $Text) { return $null }
    $max = 4000
    try { $max = [int](Get-DatabaseSetting -Name 'DatabaseMaxMessageChars' -Default 4000) } catch { $max = 4000 }
    if ($max -gt 0 -and $Text.Length -gt $max) {
        return ($Text.Substring(0, $max) + (" ...[truncated, {0} chars total; full text is in the local log file]" -f $Text.Length))
    }
    return $Text
}

function Test-ShouldWriteLogToDatabase {
    <#
      Decides whether ONE log line is stored in SQL Server (the local log file
      always receives every line). Controlled by database.json:
        DatabaseLogMode = Summary (default) | Verbose
      Summary mode keeps the tables small and useful:
        - WARN and ERROR lines are ALWAYS stored
        - empty lines and "=====" / "-----" decoration lines are skipped
        - polling endpoints (DatabaseSkipEndpoints, default /api/report-status)
          are skipped
        - each normal web request is stored ONCE (the final "HTTP response sent"
          line, which already carries method, endpoint, server, file, size, result)
        - application / scan-job lifecycle lines are stored; raw scan output is not
      Verbose mode stores every line.
    #>
    param(
        [string]$Level,
        [string]$Message,
        [string]$Endpoint
    )

    $mode = 'Summary'
    try { $mode = [string](Get-DatabaseSetting -Name 'DatabaseLogMode' -Default 'Summary') } catch { $mode = 'Summary' }
    if ($mode -eq 'Verbose') { return $true }

    if ($Level -eq 'WARN' -or $Level -eq 'ERROR') { return $true }
    if ([string]::IsNullOrWhiteSpace($Message)) { return $false }
    if ($Message -match '^[\s=\-_*#~.]+$') { return $false }

    if (-not [string]::IsNullOrWhiteSpace($Endpoint)) {
        $skip = @('/api/report-status', '/api/db-report', '/favicon.ico')
        try { $skip = @(Get-DatabaseSetting -Name 'DatabaseSkipEndpoints' -Default $skip) } catch { }
        foreach ($prefix in $skip) {
            if (-not [string]::IsNullOrWhiteSpace([string]$prefix) -and $Endpoint.StartsWith([string]$prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        }
        return ($Message -match '^(HTTP response sent|Report download completed|Queued InSpec job)')
    }

    return ($Message -match '^(=====|PowerShell Web Server|InSpec job|InSpec scans|Max concurrent|Report formatted|Testserver connection|Server stopped)')
}

function Get-PortalServiceName {
    return [string](Get-DatabaseSetting -Name 'PortalServiceName' -Default 'InSpecPortal')
}

function Get-PortalPortNumber {
    $port = 5000
    try { $port = [int](Get-DatabaseSetting -Name 'PortalPort' -Default 5000) } catch { $port = 5000 }
    return $port
}

function Test-ApplicationLogsHasUserName {
    # $true when dbo.ApplicationLogs has the UserName column (Database\007 script).
    # Checked once per process and cached, so portals whose table has not been
    # migrated yet keep logging exactly as before (just without the user name).
    # After running the 007 script, restart the portal once.
    param([Parameter(Mandatory=$true)]$Connection)

    # StrictMode 2.0 is on: reading a variable that was never set throws, so
    # fetch the cached value with Get-Variable instead of $script:Name.
    $cached = Get-Variable -Name ApplicationLogsHasUserName -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($cached -eq $true) { return $true }
    if ($cached -eq $false) { return $false }

    try {
        $cmd = $Connection.CreateCommand()
        $cmd.CommandText = "SELECT COL_LENGTH(N'dbo.ApplicationLogs', N'UserName')"
        $cmd.CommandTimeout = 10
        $val = $cmd.ExecuteScalar()
        $has = (($null -ne $val) -and ($val -isnot [System.DBNull]))
        Set-Variable -Name ApplicationLogsHasUserName -Scope Script -Value $has
        return $has
    }
    catch {
        return $false   # unknown this time - ask again on the next insert
    }
}

function Invoke-ApplicationLogsInsert {
    # Inserts one row into dbo.ApplicationLogs on an already-open connection.
    param(
        [Parameter(Mandatory=$true)]$Connection,
        [Parameter(Mandatory=$true)][datetime]$LogTimestamp,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$Payload
    )

    # Never let the optional user-name column break normal logging.
    $withUser = $false
    try {
        if (Get-Command -Name Test-ApplicationLogsHasUserName -ErrorAction SilentlyContinue) {
            $withUser = [bool](Test-ApplicationLogsHasUserName -Connection $Connection)
        }
    } catch { $withUser = $false }

    $parameters = @(
        @{ Name = '@LogTimestamp';    Type = [System.Data.SqlDbType]::DateTime2; Value = $LogTimestamp.ToUniversalTime() },
        @{ Name = '@LogLevel';        Type = [System.Data.SqlDbType]::NVarChar; Size = 10;   Value = $Payload['LogLevel'] },
        @{ Name = '@ProcessId';       Type = [System.Data.SqlDbType]::Int;      Value = $Payload['ProcessId'] },
        @{ Name = '@ThreadId';        Type = [System.Data.SqlDbType]::Int;      Value = $Payload['ThreadId'] },
        @{ Name = '@RequestMethod';   Type = [System.Data.SqlDbType]::NVarChar; Size = 20;   Value = $Payload['RequestMethod'] },
        @{ Name = '@Endpoint';        Type = [System.Data.SqlDbType]::NVarChar; Size = 500;  Value = $Payload['Endpoint'] },
        @{ Name = '@JobId';           Type = [System.Data.SqlDbType]::NVarChar; Size = 100;  Value = $Payload['JobId'] },
        @{ Name = '@ServerName';      Type = [System.Data.SqlDbType]::NVarChar; Size = 255;  Value = $Payload['ServerName'] },
        @{ Name = '@SessionId';       Type = [System.Data.SqlDbType]::NVarChar; Size = 100;  Value = $Payload['SessionId'] },
        @{ Name = '@ReportFileName';  Type = [System.Data.SqlDbType]::NVarChar; Size = 500;  Value = $Payload['ReportFileName'] },
        @{ Name = '@ReportPath';      Type = [System.Data.SqlDbType]::NVarChar; Size = 1000; Value = $Payload['ReportPath'] },
        @{ Name = '@ContentLength';   Type = [System.Data.SqlDbType]::BigInt;   Value = $Payload['ContentLength'] },
        @{ Name = '@SuccessFlag';     Type = [System.Data.SqlDbType]::Bit;      Value = $Payload['SuccessFlag'] },
        @{ Name = '@ErrorMessage';    Type = [System.Data.SqlDbType]::NVarChar; Size = -1;   Value = $Payload['ErrorMessage'] },
        @{ Name = '@Message';         Type = [System.Data.SqlDbType]::NVarChar; Size = -1;   Value = $Payload['Message'] }
    )

    $userCol = ''
    $userVal = ''
    if ($withUser) {
        $parameters += @{ Name = '@UserName'; Type = [System.Data.SqlDbType]::NVarChar; Size = 256; Value = $Payload['UserName'] }
        $userCol = ', UserName'
        $userVal = ', @UserName'
    }

    $sql = @"
INSERT INTO dbo.ApplicationLogs
(
    LogTimestamp, LogLevel, ProcessId, ThreadId, RequestMethod,
    Endpoint, JobId, ServerName, SessionId, ReportFileName, ReportPath,
    ContentLength, SuccessFlag, ErrorMessage, Message$userCol
)
VALUES
(
    @LogTimestamp, @LogLevel, @ProcessId, @ThreadId, @RequestMethod,
    @Endpoint, @JobId, @ServerName, @SessionId, @ReportFileName, @ReportPath,
    @ContentLength, @SuccessFlag, @ErrorMessage, @Message$userVal
);
"@

    return (Invoke-DatabaseInsert -Connection $Connection -TableName 'dbo.ApplicationLogs' -CommandText $sql -Parameters $parameters)
}

function Invoke-WatchdogLogsInsert {
    # Inserts one row into dbo.WatchdogLogs on an already-open connection.
    param(
        [Parameter(Mandatory=$true)]$Connection,
        [Parameter(Mandatory=$true)][datetime]$LogTimestamp,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$Payload
    )

    $parameters = @(
        @{ Name = '@LogTimestamp';     Type = [System.Data.SqlDbType]::DateTime2; Value = $LogTimestamp.ToUniversalTime() },
        @{ Name = '@LogLevel';         Type = [System.Data.SqlDbType]::NVarChar; Size = 10;  Value = $Payload['LogLevel'] },
        @{ Name = '@ServiceName';      Type = [System.Data.SqlDbType]::NVarChar; Size = 100; Value = $Payload['ServiceName'] },
        @{ Name = '@ServiceStatus';    Type = [System.Data.SqlDbType]::NVarChar; Size = 30;  Value = $Payload['ServiceStatus'] },
        @{ Name = '@RestartAttempted'; Type = [System.Data.SqlDbType]::Bit;      Value = $Payload['RestartAttempted'] },
        @{ Name = '@RestartResult';    Type = [System.Data.SqlDbType]::NVarChar; Size = 50;  Value = $Payload['RestartResult'] },
        @{ Name = '@PortNumber';       Type = [System.Data.SqlDbType]::Int;      Value = $Payload['PortNumber'] },
        @{ Name = '@Message';          Type = [System.Data.SqlDbType]::NVarChar; Size = -1;  Value = $Payload['Message'] }
    )

    $sql = @"
INSERT INTO dbo.WatchdogLogs
(
    LogTimestamp, LogLevel, ServiceName, ServiceStatus,
    RestartAttempted, RestartResult, PortNumber, Message
)
VALUES
(
    @LogTimestamp, @LogLevel, @ServiceName, @ServiceStatus,
    @RestartAttempted, @RestartResult, @PortNumber, @Message
);
"@

    return (Invoke-DatabaseInsert -Connection $Connection -TableName 'dbo.WatchdogLogs' -CommandText $sql -Parameters $parameters)
}

function Write-LogRowsToDatabase {
    # Core writer used by BOTH application and watchdog logging.
    #   1) prints both payloads to the console (BEFORE touching the database)
    #   2) inserts the row into dbo.ApplicationLogs and dbo.WatchdogLogs
    # Returns $true when at least one table accepted the row. Never throws.
    param(
        [Parameter(Mandatory=$true)][datetime]$LogTimestamp,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$ApplicationPayload,
        [Parameter(Mandatory=$true)][System.Collections.IDictionary]$WatchdogPayload
    )

    if (-not $script:DatabaseInitialized) { return $false }

    # ---- 1) PRINT TO CONSOLE FIRST (before touching the database) ----
    Write-DatabasePayloadToConsole -TableName 'dbo.ApplicationLogs' -Payload $ApplicationPayload
    Write-DatabasePayloadToConsole -TableName 'dbo.WatchdogLogs' -Payload $WatchdogPayload

    # ---- 2) NOW write to the database ----
    $connection = $null
    try {
        $connection = New-Object System.Data.SqlClient.SqlConnection (Get-SqlConnectionString -Config $script:DatabaseConfig)
        $connection.Open()

        $applicationOk = Invoke-ApplicationLogsInsert -Connection $connection -LogTimestamp $LogTimestamp -Payload $ApplicationPayload
        $watchdogOk    = Invoke-WatchdogLogsInsert    -Connection $connection -LogTimestamp $LogTimestamp -Payload $WatchdogPayload

        if ($applicationOk -or $watchdogOk) { $script:LastDatabaseError = $null }
        return ($applicationOk -or $watchdogOk)
    }
    catch {
        $script:LastDatabaseError = $_.Exception.Message
        Write-DatabaseDebugLine ("[DB-DEBUG] INSERT FAILED (could not connect/open database): {0}" -f $_.Exception.Message)
        return $false
    }
    finally {
        if ($connection) { $connection.Dispose() }
    }
}

function Write-WatchdogLogToDatabase {
    param(
        [Parameter(Mandatory=$true)][datetime]$LogTimestamp,
        [Parameter(Mandatory=$true)][ValidateSet('INFO','WARN','ERROR','DEBUG')][string]$LogLevel,
        [Parameter(Mandatory=$true)][string]$ServiceName,
        [Parameter(Mandatory=$true)][string]$ServiceStatus,
        [Parameter(Mandatory=$true)][bool]$RestartAttempted,
        [Parameter(Mandatory=$true)][string]$RestartResult,
        [Parameter(Mandatory=$true)][int]$PortNumber,
        [AllowEmptyString()][Parameter(Mandatory=$true)][string]$Message
    )

    if (-not $script:DatabaseInitialized) { return $false }

    $iso = $LogTimestamp.ToUniversalTime().ToString('o')

    $watchdogPayload = [ordered]@{
        LogTimestamp     = $iso
        LogLevel         = $LogLevel
        ServiceName      = $ServiceName
        ServiceStatus    = $ServiceStatus
        RestartAttempted = $RestartAttempted
        RestartResult    = $RestartResult
        PortNumber       = $PortNumber
        Message          = $Message
    }

    $errorText = $null
    if ($LogLevel -eq 'ERROR') { $errorText = $Message }

    $applicationPayload = [ordered]@{
        LogTimestamp   = $iso
        LogLevel       = $LogLevel
        ProcessId      = $PID
        ThreadId       = [System.Threading.Thread]::CurrentThread.ManagedThreadId
        RequestMethod  = $null
        Endpoint       = $null
        JobId          = $null
        ServerName     = $null
        SessionId      = $null
        ReportFileName = $null
        ReportPath     = $null
        ContentLength  = 0
        SuccessFlag    = $null
        ErrorMessage   = (ConvertTo-NullIfEmpty $errorText)
        Message        = "[Watchdog] $Message"
    }

    return (Write-LogRowsToDatabase -LogTimestamp $LogTimestamp -ApplicationPayload $applicationPayload -WatchdogPayload $watchdogPayload)
}

function Write-ApplicationLogToDatabase {
    param(
        [Parameter(Mandatory=$true)][datetime]$LogTimestamp,
        [Parameter(Mandatory=$true)][ValidateSet('INFO','WARN','ERROR','DEBUG')][string]$LogLevel,
        [int]$ProcessId = 0,
        [int]$ThreadId = 0,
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
        [string]$ErrorMessage = $null,
        [AllowEmptyString()][Parameter(Mandatory=$true)][string]$Message
    )

    if (-not $script:DatabaseInitialized) { return $false }

    # Optional text columns: store SQL NULL rather than ''.
    # NOTE: separate local variables are used on purpose. Re-assigning $null to a
    # [string]-typed parameter variable would silently turn it back into ''.
    $vRequestMethod  = ConvertTo-NullIfEmpty $RequestMethod
    $vEndpoint       = ConvertTo-NullIfEmpty $Endpoint
    $vJobId          = ConvertTo-NullIfEmpty $JobId
    $vServerName     = ConvertTo-NullIfEmpty $ServerName
    $vSessionId      = ConvertTo-NullIfEmpty $SessionId
    $vUserName       = ConvertTo-NullIfEmpty $UserName
    $vReportFileName = ConvertTo-NullIfEmpty $ReportFileName
    $vReportPath     = ConvertTo-NullIfEmpty $ReportPath
    $vErrorMessage   = ConvertTo-NullIfEmpty $ErrorMessage

    $successValue = $null
    if ($null -ne $SuccessFlag) { $successValue = [bool]$SuccessFlag }

    $iso = $LogTimestamp.ToUniversalTime().ToString('o')

    $applicationPayload = [ordered]@{
        LogTimestamp   = $iso
        LogLevel       = $LogLevel
        ProcessId      = $ProcessId
        ThreadId       = $ThreadId
        RequestMethod  = $vRequestMethod
        Endpoint       = $vEndpoint
        JobId          = $vJobId
        ServerName     = $vServerName
        SessionId      = $vSessionId
        UserName       = $vUserName
        ReportFileName = $vReportFileName
        ReportPath     = $vReportPath
        ContentLength  = $ContentLength
        SuccessFlag    = $successValue
        ErrorMessage   = $vErrorMessage
        Message        = $Message
    }

    # Same log, expressed in the dbo.WatchdogLogs columns.
    $watchdogPayload = [ordered]@{
        LogTimestamp     = $iso
        LogLevel         = $LogLevel
        ServiceName      = (Get-PortalServiceName)
        ServiceStatus    = 'RUNNING'
        RestartAttempted = $false
        RestartResult    = 'NONE'
        PortNumber       = (Get-PortalPortNumber)
        Message          = $Message
    }

    return (Write-LogRowsToDatabase -LogTimestamp $LogTimestamp -ApplicationPayload $applicationPayload -WatchdogPayload $watchdogPayload)
}

function Test-DatabaseWrite {
    <#
      Verifies that the configured login can INSERT into ALL logging tables
      (WatchdogLogs and ApplicationLogs). The INSERTs are
      wrapped in a transaction and rolled back, so no test rows are left
      behind. This catches the common situation where SQL connectivity
      succeeds but a table is missing or the login lacks INSERT permission.
    #>
    if (-not $script:DatabaseConfig) {
        throw 'Database has not been initialized. Call Initialize-Database first.'
    }
    if (-not $script:DatabaseInitialized) { return $false }

    $connection = $null
    $transaction = $null
    $command = $null
    try {
        $connection = New-Object System.Data.SqlClient.SqlConnection (Get-SqlConnectionString -Config $script:DatabaseConfig)
        $connection.Open()
        $transaction = $connection.BeginTransaction()
        $command = $connection.CreateCommand()
        $command.Transaction = $transaction
        $command.CommandTimeout = Get-DatabaseCommandTimeout

        $command.CommandText = @"
INSERT INTO dbo.WatchdogLogs
(LogTimestamp, LogLevel, ServiceName, ServiceStatus, RestartAttempted, RestartResult, PortNumber, Message)
VALUES
(@TestTimestamp, N'INFO', N'DB_TEST', N'TEST', 0, N'TEST_ROLLBACK', 0, N'Database INSERT permission test - rolled back');

INSERT INTO dbo.ApplicationLogs
(LogTimestamp, LogLevel, ProcessId, ThreadId, RequestMethod, Endpoint, JobId, ServerName, SessionId, ReportFileName, ReportPath, ContentLength, SuccessFlag, ErrorMessage, Message)
VALUES
(@TestTimestamp, N'INFO', 0, 0, N'TEST', N'/database-test', N'00000000-0000-0000-0000-000000000001', N'DB-TEST', NULL, NULL, NULL, 0, 1, NULL, N'Database INSERT permission test - rolled back');

"@
        [void](New-SqlParameter -Command $command -Name '@TestTimestamp' -Type ([System.Data.SqlDbType]::DateTime2))
        $command.Parameters['@TestTimestamp'].Value = (Get-Date).ToUniversalTime()
        [void]$command.ExecuteNonQuery()
        $transaction.Rollback()
        $transaction = $null
        $script:LastDatabaseError = $null
        return $true
    }
    catch {
        if ($transaction) { try { $transaction.Rollback() } catch { } }
        $script:LastDatabaseError = $_.Exception.Message
        return $false
    }
    finally {
        if ($command) { $command.Dispose() }
        if ($connection) { $connection.Dispose() }
    }
}

function Test-DatabaseConnection {
    if (-not $script:DatabaseConfig) {
        throw 'Database has not been initialized. Call Initialize-Database first.'
    }
    if (-not $script:DatabaseInitialized) { return $false }

    $connection = $null
    try {
        $connection = New-Object System.Data.SqlClient.SqlConnection (Get-SqlConnectionString -Config $script:DatabaseConfig)
        $connection.Open()
        $script:LastDatabaseError = $null
        return ($connection.State -eq [System.Data.ConnectionState]::Open)
    }
    catch {
        $script:LastDatabaseError = $_.Exception.Message
        return $false
    }
    finally {
        if ($connection) { $connection.Dispose() }
    }
}

function Get-LastDatabaseError {
    return $script:LastDatabaseError
}

# ============================================================
# Reports (READ-ONLY) - built from dbo.ApplicationLogs and dbo.WatchdogLogs.
# Used by the "Portal Reports" section of templates\index.html through
#   GET /api/db-report            -> list of available reports
#   GET /api/db-report/<id>?days=N -> one report (N = 0 means all time)
# Only the fixed, whitelisted queries below can run; the only input that
# reaches SQL is @Since (a date parameter). Nothing is ever written.
# Notes about the data:
#   - Every application log is mirrored into WatchdogLogs with ServiceStatus
#     'RUNNING', and every watchdog log is mirrored into ApplicationLogs with a
#     "[Watchdog] " prefix. The queries below filter those mirror rows out.
#   - Timestamps are stored in UTC. The page shows them in the browser's time.
# ============================================================

function Get-PortalReportDefinitions {
    $appFilter = "LogTimestamp >= @Since AND Message NOT LIKE '[[]Watchdog]%'"

    $jobCte = @"
WITH j AS (
  SELECT JobId,
    MAX(ServerName) AS ServerName,
    MAX(ReportFileName) AS ReportFileName,
    MIN(CASE WHEN Message LIKE 'Queued InSpec job%' THEN LogTimestamp END) AS QueuedAt,
    MIN(CASE WHEN Message LIKE 'InSpec job % starting for%' THEN LogTimestamp END) AS StartedAt,
    MAX(CASE WHEN Message LIKE 'InSpec job % finished.%' OR Message LIKE 'InSpec job % threw unexpectedly%' THEN LogTimestamp END) AS FinishedAt,
    MAX(CASE WHEN Message LIKE '%finished. Success=True%' THEN 1 ELSE 0 END) AS Ok,
    MAX(CASE WHEN Message LIKE '%finished. Success=False%' OR Message LIKE '%threw unexpectedly%' THEN 1 ELSE 0 END) AS Bad,
    MAX(CASE WHEN LogLevel = 'ERROR' THEN COALESCE(ErrorMessage, Message) END) AS LastError
  FROM dbo.ApplicationLogs
  WHERE JobId IS NOT NULL AND $appFilter
  GROUP BY JobId
), jr AS (
  SELECT *,
    CASE WHEN Ok = 1 THEN 'Success' WHEN Bad = 1 THEN 'Failed' WHEN StartedAt IS NOT NULL THEN 'Running / incomplete' ELSE 'Queued' END AS Result,
    CASE WHEN StartedAt IS NOT NULL AND FinishedAt IS NOT NULL THEN DATEDIFF(SECOND, StartedAt, FinishedAt) END AS DurationSec,
    CASE WHEN QueuedAt IS NOT NULL AND StartedAt IS NOT NULL THEN DATEDIFF(SECOND, QueuedAt, StartedAt) END AS WaitSec
  FROM j
)
"@

    $defs = [ordered]@{}

    # Always-visible "Portal Activity" strip at the top of the page (ignores the period selector).
    $defs['portal-activity'] = @{
        Group = 'Overview'; Title = 'Portal activity'; Layout = 'kpi'; Hidden = $true
        Description = 'All-time totals and last 24 hours (within the log retention period).'
        Sql = @"
DECLARE @uu int = NULL;
IF COL_LENGTH(N'dbo.ApplicationLogs', N'UserName') IS NOT NULL
  EXEC sp_executesql N'SELECT @n = COUNT(DISTINCT LOWER(UserName)) FROM dbo.ApplicationLogs WHERE UserName IS NOT NULL AND Message NOT LIKE ''[[]Watchdog]%''', N'@n int OUTPUT', @n = @uu OUTPUT;
SELECT
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE Message NOT LIKE '[[]Watchdog]%' AND Message LIKE 'HTTP response sent%') AS TotalAccesses,
  (SELECT COUNT(DISTINCT SessionId) FROM dbo.ApplicationLogs WHERE Message NOT LIKE '[[]Watchdog]%' AND SessionId IS NOT NULL) AS UniqueSessions,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE Message NOT LIKE '[[]Watchdog]%' AND Message LIKE '%finished. Success=True%') AS ReportsGenerated,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE LogTimestamp >= DATEADD(HOUR, -24, SYSUTCDATETIME()) AND Message NOT LIKE '[[]Watchdog]%' AND Message LIKE '%finished. Success=True%') AS ReportsLast24h,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE Message NOT LIKE '[[]Watchdog]%' AND (Message LIKE '%finished. Success=False%' OR Message LIKE '%threw unexpectedly%')) AS FailedAttempts,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE LogTimestamp >= DATEADD(HOUR, -24, SYSUTCDATETIME()) AND Message NOT LIKE '[[]Watchdog]%' AND Message LIKE 'HTTP response sent%') AS AccessesLast24h,
  @uu AS UniqueUsers
"@
        Columns = @(
            @{ k='TotalAccesses';    l='Total accesses';    t='num' }
            @{ k='UniqueSessions';   l='Unique sessions';   t='num' }
            @{ k='ReportsGenerated'; l='Reports generated'; t='num' }
            @{ k='ReportsLast24h';   l='Reports last 24h';  t='num' }
            @{ k='FailedAttempts';   l='Failed attempts';   t='num' }
            @{ k='AccessesLast24h';  l='Accesses last 24h'; t='num' }
            @{ k='UniqueUsers';      l='Unique users';      t='num' }
        )
    }

    $defs['summary'] = @{
        Group = 'Overview'; Title = 'Summary dashboard'; Layout = 'kpi'
        Description = 'Key numbers for the selected period: requests, scans, downloads, errors and watchdog restarts.'
        Sql = @"
SELECT
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND Message LIKE 'HTTP response sent%') AS Requests,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND Message LIKE 'HTTP response sent%' AND SuccessFlag = 0) AS FailedRequests,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND Message LIKE 'Queued InSpec job%') AS ScansQueued,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND Message LIKE '%finished. Success=True%') AS ScansSucceeded,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND (Message LIKE '%finished. Success=False%' OR Message LIKE '%threw unexpectedly%')) AS ScansFailed,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND Message LIKE 'Report download completed%') AS Downloads,
  (SELECT COUNT(DISTINCT ServerName) FROM dbo.ApplicationLogs WHERE $appFilter AND ServerName IS NOT NULL) AS ServersTargeted,
  (SELECT COUNT(DISTINCT SessionId) FROM dbo.ApplicationLogs WHERE $appFilter AND SessionId IS NOT NULL) AS Sessions,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND LogLevel = 'ERROR') AS ErrorLines,
  (SELECT COUNT(*) FROM dbo.ApplicationLogs WHERE $appFilter AND LogLevel = 'WARN') AS WarningLines,
  (SELECT COUNT(*) FROM dbo.WatchdogLogs WHERE LogTimestamp >= @Since AND ServiceStatus <> 'RUNNING' AND RestartAttempted = 1) AS WatchdogRestarts,
  (SELECT TOP 1 ServiceStatus FROM dbo.WatchdogLogs WHERE ServiceStatus <> 'RUNNING' ORDER BY LogTimestamp DESC, WatchdogLogId DESC) AS LastWatchdogStatus
"@
        Columns = @(
            @{ k='Requests';         l='Web requests';          t='num' }
            @{ k='FailedRequests';   l='Failed requests';       t='num' }
            @{ k='ScansQueued';      l='Scans queued';          t='num' }
            @{ k='ScansSucceeded';   l='Scans succeeded';       t='num' }
            @{ k='ScansFailed';      l='Scans failed';          t='num' }
            @{ k='Downloads';        l='Report downloads';      t='num' }
            @{ k='ServersTargeted';  l='Servers targeted';      t='num' }
            @{ k='Sessions';         l='Browser sessions';      t='num' }
            @{ k='ErrorLines';       l='Error log lines';       t='num' }
            @{ k='WarningLines';     l='Warning log lines';     t='num' }
            @{ k='WatchdogRestarts'; l='Watchdog restarts';     t='num' }
            @{ k='LastWatchdogStatus'; l='Last watchdog status'; t='status' }
        )
    }

    $defs['daily-activity'] = @{
        Group = 'Overview'; Title = 'Daily activity'; ChartLabel = 'Day'; ChartValue = 'Requests'
        Description = 'Web requests, scans, downloads and errors per day (day boundaries are UTC).'
        Sql = @"
SELECT CONVERT(varchar(10), LogTimestamp, 23) AS Day,
  SUM(CASE WHEN Message LIKE 'HTTP response sent%' THEN 1 ELSE 0 END) AS Requests,
  SUM(CASE WHEN Message LIKE 'HTTP response sent%' AND SuccessFlag = 0 THEN 1 ELSE 0 END) AS FailedRequests,
  SUM(CASE WHEN Message LIKE 'Queued InSpec job%' THEN 1 ELSE 0 END) AS ScansQueued,
  SUM(CASE WHEN Message LIKE 'Report download completed%' THEN 1 ELSE 0 END) AS Downloads,
  SUM(CASE WHEN LogLevel = 'ERROR' THEN 1 ELSE 0 END) AS Errors
FROM dbo.ApplicationLogs WHERE $appFilter
GROUP BY CONVERT(varchar(10), LogTimestamp, 23)
ORDER BY Day DESC
"@
        Columns = @(
            @{ k='Day'; l='Day (UTC)'; t='text' }, @{ k='Requests'; l='Requests'; t='num' }
            @{ k='FailedRequests'; l='Failed requests'; t='num' }, @{ k='ScansQueued'; l='Scans queued'; t='num' }
            @{ k='Downloads'; l='Downloads'; t='num' }, @{ k='Errors'; l='Error lines'; t='num' }
        )
    }

    $defs['hourly-activity'] = @{
        Group = 'Overview'; Hidden = $true; Title = 'Busiest hours'; ChartLabel = 'Hour'; ChartValue = 'Requests'
        Description = 'Requests and scans by hour of day (UTC) - shows when the portal is used most.'
        Sql = @"
SELECT RIGHT('0' + CAST(DATEPART(HOUR, LogTimestamp) AS varchar(2)), 2) + ':00' AS Hour,
  SUM(CASE WHEN Message LIKE 'HTTP response sent%' THEN 1 ELSE 0 END) AS Requests,
  SUM(CASE WHEN Message LIKE 'Queued InSpec job%' THEN 1 ELSE 0 END) AS ScansQueued
FROM dbo.ApplicationLogs WHERE $appFilter
GROUP BY DATEPART(HOUR, LogTimestamp)
ORDER BY DATEPART(HOUR, LogTimestamp)
"@
        Columns = @( @{ k='Hour'; l='Hour (UTC)'; t='text' }, @{ k='Requests'; l='Requests'; t='num' }, @{ k='ScansQueued'; l='Scans queued'; t='num' } )
    }

    $defs['scan-jobs'] = @{
        Group = 'InSpec scans'; Title = 'Scan jobs'
        Description = 'One row per InSpec scan job: target server, queue wait, run time and result.'
        Sql = @"
$jobCte
SELECT TOP 500 JobId, ServerName, ReportFileName, QueuedAt, StartedAt, FinishedAt, WaitSec, DurationSec, Result, LastError
FROM jr ORDER BY COALESCE(QueuedAt, StartedAt, FinishedAt) DESC
"@
        Columns = @(
            @{ k='QueuedAt'; l='Queued'; t='dt' }, @{ k='ServerName'; l='Server'; t='text' }
            @{ k='Result'; l='Result'; t='status' }, @{ k='WaitSec'; l='Queue wait'; t='dur' }
            @{ k='DurationSec'; l='Scan time'; t='dur' }, @{ k='FinishedAt'; l='Finished'; t='dt' }
            @{ k='ReportFileName'; l='Report file'; t='text' }, @{ k='LastError'; l='Error'; t='text' }
            @{ k='JobId'; l='Job id'; t='text' }
        )
    }

    $defs['scans-by-server'] = @{
        Group = 'InSpec scans'; Title = 'Scans by server'; ChartLabel = 'ServerName'; ChartValue = 'Scans'
        Description = 'For every target server: number of scans, success rate, average scan time and last scan.'
        Sql = @"
$jobCte
SELECT TOP 500 COALESCE(ServerName, '(unknown)') AS ServerName,
  COUNT(*) AS Scans,
  SUM(CASE WHEN Result = 'Success' THEN 1 ELSE 0 END) AS Succeeded,
  SUM(CASE WHEN Result = 'Failed' THEN 1 ELSE 0 END) AS Failed,
  CAST(100.0 * SUM(CASE WHEN Result = 'Success' THEN 1 ELSE 0 END) / NULLIF(SUM(CASE WHEN Result IN ('Success','Failed') THEN 1 ELSE 0 END), 0) AS decimal(5,1)) AS SuccessRatePct,
  AVG(DurationSec) AS AvgScanSec,
  MAX(COALESCE(FinishedAt, StartedAt, QueuedAt)) AS LastScan
FROM jr GROUP BY COALESCE(ServerName, '(unknown)')
ORDER BY Scans DESC, LastScan DESC
"@
        Columns = @(
            @{ k='ServerName'; l='Server'; t='text' }, @{ k='Scans'; l='Scans'; t='num' }
            @{ k='Succeeded'; l='Succeeded'; t='num' }, @{ k='Failed'; l='Failed'; t='num' }
            @{ k='SuccessRatePct'; l='Success rate'; t='pct' }, @{ k='AvgScanSec'; l='Avg scan time'; t='dur' }
            @{ k='LastScan'; l='Last scan'; t='dt' }
        )
    }

    $defs['scan-failures'] = @{
        Group = 'InSpec scans'; Title = 'Failed scans'
        Description = 'Only the scan jobs that failed, with the error that was logged.'
        Sql = @"
$jobCte
SELECT TOP 500 QueuedAt, StartedAt, ServerName, DurationSec, LastError, JobId
FROM jr WHERE Result = 'Failed' ORDER BY COALESCE(QueuedAt, StartedAt, FinishedAt) DESC
"@
        Columns = @(
            @{ k='QueuedAt'; l='Queued'; t='dt' }, @{ k='ServerName'; l='Server'; t='text' }
            @{ k='DurationSec'; l='Scan time'; t='dur' }, @{ k='LastError'; l='Error'; t='text' }, @{ k='JobId'; l='Job id'; t='text' }
        )
    }

    $defs['user-activity'] = @{
        Group = 'Usage'; Title = 'Users and report clicks'; ChartLabel = 'UserName'; ChartValue = 'ReportClicks'
        Description = 'Per user name: how many times Generate InSpec Report was clicked, how many scans succeeded or failed, servers scanned and last click.'
        Sql = @"
WITH uj AS (
  SELECT JobId,
    MAX(UserName) AS UserName,
    MAX(ServerName) AS ServerName,
    MAX(SessionId) AS SessionId,
    MIN(CASE WHEN Message LIKE 'Queued InSpec job%' THEN LogTimestamp END) AS QueuedAt,
    MAX(CASE WHEN Message LIKE '%finished. Success=True%' THEN 1 ELSE 0 END) AS Ok,
    MAX(CASE WHEN Message LIKE '%finished. Success=False%' OR Message LIKE '%threw unexpectedly%' THEN 1 ELSE 0 END) AS Bad
  FROM dbo.ApplicationLogs
  WHERE JobId IS NOT NULL AND UserName IS NOT NULL AND $appFilter
  GROUP BY JobId
)
SELECT TOP 500 LOWER(UserName) AS UserName,
  SUM(CASE WHEN QueuedAt IS NOT NULL THEN 1 ELSE 0 END) AS ReportClicks,
  SUM(CASE WHEN Ok = 1 THEN 1 ELSE 0 END) AS Succeeded,
  SUM(CASE WHEN Ok = 0 AND Bad = 1 THEN 1 ELSE 0 END) AS Failed,
  COUNT(DISTINCT ServerName) AS Servers,
  COUNT(DISTINCT SessionId) AS Sessions,
  MIN(QueuedAt) AS FirstClick,
  MAX(QueuedAt) AS LastClick
FROM uj
GROUP BY LOWER(UserName)
ORDER BY ReportClicks DESC, LastClick DESC
"@
        Columns = @(
            @{ k='UserName'; l='User name'; t='text' }, @{ k='ReportClicks'; l='Report clicks'; t='num' }
            @{ k='Succeeded'; l='Succeeded'; t='num' }, @{ k='Failed'; l='Failed'; t='num' }
            @{ k='Servers'; l='Servers scanned'; t='num' }, @{ k='Sessions'; l='Sessions'; t='num' }
            @{ k='FirstClick'; l='First click'; t='dt' }, @{ k='LastClick'; l='Last click'; t='dt' }
        )
    }

    $defs['users-per-day'] = @{
        Group = 'Usage'; Title = 'Unique users per day'; ChartLabel = 'Day'; ChartValue = 'UniqueUsers'
        Description = 'Per day: distinct user names, distinct browser sessions and Generate InSpec Report clicks (day boundaries are UTC).'
        Sql = @"
SELECT CONVERT(varchar(10), LogTimestamp, 23) AS Day,
  COUNT(DISTINCT LOWER(UserName)) AS UniqueUsers,
  COUNT(DISTINCT SessionId) AS UniqueSessions,
  SUM(CASE WHEN Message LIKE 'Queued InSpec job%' THEN 1 ELSE 0 END) AS ReportClicks
FROM dbo.ApplicationLogs WHERE $appFilter
GROUP BY CONVERT(varchar(10), LogTimestamp, 23)
ORDER BY Day DESC
"@
        Columns = @(
            @{ k='Day'; l='Day (UTC)'; t='text' }, @{ k='UniqueUsers'; l='Unique users'; t='num' }
            @{ k='UniqueSessions'; l='Unique sessions'; t='num' }, @{ k='ReportClicks'; l='Report clicks'; t='num' }
        )
    }

    $defs['report-access'] = @{
        Group = 'Usage'; Title = 'Report views and downloads'; ChartLabel = 'ReportFileName'; ChartValue = 'Views'
        Description = 'How often each saved report was opened in the page and downloaded.'
        Sql = @"
SELECT TOP 500 ReportFileName,
  MAX(ServerName) AS ServerName,
  SUM(CASE WHEN Endpoint LIKE '/api/report/%' AND Message LIKE 'HTTP response sent%' AND SuccessFlag = 1 THEN 1 ELSE 0 END) AS Views,
  SUM(CASE WHEN Message LIKE 'Report download completed%' THEN 1 ELSE 0 END) AS Downloads,
  SUM(CASE WHEN Message LIKE 'HTTP response sent%' AND SuccessFlag = 0 THEN 1 ELSE 0 END) AS FailedAttempts,
  SUM(CASE WHEN Message LIKE 'HTTP response sent%' OR Message LIKE 'Report download completed%' THEN ContentLength ELSE 0 END) AS BytesServed,
  MAX(LogTimestamp) AS LastAccessed
FROM dbo.ApplicationLogs
WHERE $appFilter AND ReportFileName IS NOT NULL AND (Endpoint LIKE '/api/report/%' OR Endpoint LIKE '/api/download/%')
GROUP BY ReportFileName
ORDER BY SUM(CASE WHEN Endpoint LIKE '/api/report/%' AND Message LIKE 'HTTP response sent%' AND SuccessFlag = 1 THEN 1 ELSE 0 END) + SUM(CASE WHEN Message LIKE 'Report download completed%' THEN 1 ELSE 0 END) DESC, MAX(LogTimestamp) DESC
"@
        Columns = @(
            @{ k='ReportFileName'; l='Report file'; t='text' }, @{ k='ServerName'; l='Server'; t='text' }
            @{ k='Views'; l='Views'; t='num' }, @{ k='Downloads'; l='Downloads'; t='num' }
            @{ k='FailedAttempts'; l='Failed attempts'; t='num' }, @{ k='BytesServed'; l='Data served'; t='bytes' }
            @{ k='LastAccessed'; l='Last accessed'; t='dt' }
        )
    }

    $defs['endpoint-usage'] = @{
        Group = 'Usage'; Hidden = $true; Title = 'Endpoint usage'; ChartLabel = 'Endpoint'; ChartValue = 'Requests'
        Description = 'Requests per page/API endpoint with success rate and data served.'
        Sql = @"
SELECT RequestMethod,
  CASE WHEN Endpoint LIKE '/api/report/%' THEN '/api/report/{file}'
       WHEN Endpoint LIKE '/api/download/%' THEN '/api/download/{file}' ELSE Endpoint END AS Endpoint,
  COUNT(*) AS Requests,
  SUM(CASE WHEN SuccessFlag = 1 THEN 1 ELSE 0 END) AS Succeeded,
  SUM(CASE WHEN SuccessFlag = 0 THEN 1 ELSE 0 END) AS Failed,
  CAST(100.0 * SUM(CASE WHEN SuccessFlag = 1 THEN 1 ELSE 0 END) / NULLIF(SUM(CASE WHEN SuccessFlag IS NOT NULL THEN 1 ELSE 0 END), 0) AS decimal(5,1)) AS SuccessRatePct,
  SUM(ContentLength) AS BytesServed,
  MAX(LogTimestamp) AS LastCall
FROM dbo.ApplicationLogs
WHERE $appFilter AND Endpoint IS NOT NULL AND (Message LIKE 'HTTP response sent%' OR Message LIKE 'Report download completed%')
GROUP BY RequestMethod,
  CASE WHEN Endpoint LIKE '/api/report/%' THEN '/api/report/{file}'
       WHEN Endpoint LIKE '/api/download/%' THEN '/api/download/{file}' ELSE Endpoint END
ORDER BY Requests DESC
"@
        Columns = @(
            @{ k='RequestMethod'; l='Method'; t='text' }, @{ k='Endpoint'; l='Endpoint'; t='text' }
            @{ k='Requests'; l='Requests'; t='num' }, @{ k='Succeeded'; l='Succeeded'; t='num' }, @{ k='Failed'; l='Failed'; t='num' }
            @{ k='SuccessRatePct'; l='Success rate'; t='pct' }, @{ k='BytesServed'; l='Data served'; t='bytes' }, @{ k='LastCall'; l='Last call'; t='dt' }
        )
    }

    $defs['sessions'] = @{
        Group = 'Usage'; Hidden = $true; Title = 'Browser sessions'
        Description = 'Activity per browser session (the portal stores a session id, not a user name).'
        Sql = @"
SELECT TOP 200 SessionId,
  MIN(LogTimestamp) AS FirstSeen, MAX(LogTimestamp) AS LastSeen,
  SUM(CASE WHEN Message LIKE 'HTTP response sent%' THEN 1 ELSE 0 END) AS Requests,
  COUNT(DISTINCT ServerName) AS Servers, MAX(ServerName) AS LastServer,
  SUM(CASE WHEN Message LIKE 'Queued InSpec job%' THEN 1 ELSE 0 END) AS ScansQueued,
  SUM(CASE WHEN LogLevel = 'ERROR' THEN 1 ELSE 0 END) AS Errors
FROM dbo.ApplicationLogs
WHERE $appFilter AND SessionId IS NOT NULL
GROUP BY SessionId ORDER BY MAX(LogTimestamp) DESC
"@
        Columns = @(
            @{ k='SessionId'; l='Session'; t='text' }, @{ k='FirstSeen'; l='First seen'; t='dt' }, @{ k='LastSeen'; l='Last seen'; t='dt' }
            @{ k='Requests'; l='Requests'; t='num' }, @{ k='Servers'; l='Servers'; t='num' }, @{ k='LastServer'; l='Last server'; t='text' }
            @{ k='ScansQueued'; l='Scans queued'; t='num' }, @{ k='Errors'; l='Errors'; t='num' }
        )
    }

    $defs['errors'] = @{
        Group = 'Errors'; Title = 'Errors and warnings'
        Description = 'Latest 500 ERROR / WARN log lines with endpoint, server and job.'
        Sql = @"
SELECT TOP 500 LogTimestamp, LogLevel, RequestMethod, Endpoint, ServerName, JobId,
  COALESCE(ErrorMessage, Message) AS Detail
FROM dbo.ApplicationLogs
WHERE $appFilter AND LogLevel IN ('ERROR','WARN')
ORDER BY LogTimestamp DESC, ApplicationLogId DESC
"@
        Columns = @(
            @{ k='LogTimestamp'; l='Time'; t='dt' }, @{ k='LogLevel'; l='Level'; t='status' }
            @{ k='RequestMethod'; l='Method'; t='text' }, @{ k='Endpoint'; l='Endpoint'; t='text' }
            @{ k='ServerName'; l='Server'; t='text' }, @{ k='Detail'; l='Detail'; t='text' }, @{ k='JobId'; l='Job id'; t='text' }
        )
    }

    $defs['error-summary'] = @{
        Group = 'Errors'; Hidden = $true; Title = 'Top errors'; ChartLabel = 'Detail'; ChartValue = 'Occurrences'
        Description = 'The same error text grouped together, most frequent first.'
        Sql = @"
SELECT TOP 100 LEFT(COALESCE(ErrorMessage, Message), 200) AS Detail,
  MAX(LogLevel) AS LogLevel, COUNT(*) AS Occurrences,
  MIN(LogTimestamp) AS FirstSeen, MAX(LogTimestamp) AS LastSeen
FROM dbo.ApplicationLogs
WHERE $appFilter AND LogLevel IN ('ERROR','WARN')
GROUP BY LEFT(COALESCE(ErrorMessage, Message), 200)
ORDER BY Occurrences DESC, LastSeen DESC
"@
        Columns = @(
            @{ k='Detail'; l='Error / warning'; t='text' }, @{ k='LogLevel'; l='Level'; t='status' }
            @{ k='Occurrences'; l='Count'; t='num' }, @{ k='FirstSeen'; l='First seen'; t='dt' }, @{ k='LastSeen'; l='Last seen'; t='dt' }
        )
    }

    $defs['app-starts'] = @{
        Group = 'Portal & watchdog'; Hidden = $true; Title = 'Portal starts and stops'
        Description = 'Every time the portal process started or stopped (with process id).'
        Sql = @"
SELECT TOP 500 LogTimestamp, LogLevel, ProcessId, Message
FROM dbo.ApplicationLogs
WHERE $appFilter AND (Message LIKE '%APPLICATION STARTED%' OR Message LIKE 'PowerShell Web Server started%' OR Message LIKE 'Server stopped%')
ORDER BY LogTimestamp DESC, ApplicationLogId DESC
"@
        Columns = @( @{ k='LogTimestamp'; l='Time'; t='dt' }, @{ k='LogLevel'; l='Level'; t='status' }, @{ k='ProcessId'; l='Process id'; t='text' }, @{ k='Message'; l='Message'; t='text' } )
    }

    $defs['watchdog-summary'] = @{
        Group = 'Portal & watchdog'; Hidden = $true; Title = 'Watchdog status summary'; ChartLabel = 'ServiceStatus'; ChartValue = 'Events'
        Description = 'How many watchdog events were recorded per service status and restart result.'
        Sql = @"
SELECT ServiceName, ServiceStatus, RestartResult, COUNT(*) AS Events,
  MIN(LogTimestamp) AS FirstSeen, MAX(LogTimestamp) AS LastSeen
FROM dbo.WatchdogLogs
WHERE LogTimestamp >= @Since AND ServiceStatus <> 'RUNNING'
GROUP BY ServiceName, ServiceStatus, RestartResult
ORDER BY Events DESC
"@
        Columns = @(
            @{ k='ServiceName'; l='Service'; t='text' }, @{ k='ServiceStatus'; l='Status'; t='status' }, @{ k='RestartResult'; l='Restart result'; t='text' }
            @{ k='Events'; l='Events'; t='num' }, @{ k='FirstSeen'; l='First seen'; t='dt' }, @{ k='LastSeen'; l='Last seen'; t='dt' }
        )
    }

    $defs['downtime'] = @{
        Group = 'Portal & watchdog'; Title = 'Downtime incidents'
        Description = 'Each time the watchdog found the portal DOWN, and when it was next seen UP.'
        Sql = @"
WITH w AS (
  SELECT WatchdogLogId, LogTimestamp, ServiceStatus, RestartResult, Message,
    LAG(ServiceStatus) OVER (ORDER BY LogTimestamp, WatchdogLogId) AS PrevStatus
  FROM dbo.WatchdogLogs WHERE LogTimestamp >= @Since AND ServiceStatus <> 'RUNNING'
)
SELECT TOP 500 d.LogTimestamp AS DownAt, r.LogTimestamp AS RecoveredAt,
  DATEDIFF(SECOND, d.LogTimestamp, r.LogTimestamp) AS DowntimeSec,
  CASE WHEN r.LogTimestamp IS NULL THEN 'Not recovered' ELSE 'Recovered' END AS Outcome, d.Message
FROM w d
OUTER APPLY (SELECT TOP 1 x.LogTimestamp FROM w x WHERE x.ServiceStatus = 'UP' AND x.LogTimestamp > d.LogTimestamp ORDER BY x.LogTimestamp, x.WatchdogLogId) r
WHERE d.ServiceStatus = 'DOWN' AND (d.PrevStatus IS NULL OR d.PrevStatus <> 'DOWN')
ORDER BY d.LogTimestamp DESC
"@
        Columns = @(
            @{ k='DownAt'; l='Went down'; t='dt' }, @{ k='RecoveredAt'; l='Back up'; t='dt' }, @{ k='DowntimeSec'; l='Downtime'; t='dur' }
            @{ k='Outcome'; l='Outcome'; t='status' }, @{ k='Message'; l='Message'; t='text' }
        )
    }

    $defs['watchdog-events'] = @{
        Group = 'Portal & watchdog'; Hidden = $true; Title = 'Watchdog event log'
        Description = 'Latest 500 watchdog events (health checks, restarts, failures).'
        Sql = @"
SELECT TOP 500 LogTimestamp, LogLevel, ServiceName, ServiceStatus, RestartAttempted, RestartResult, PortNumber, Message
FROM dbo.WatchdogLogs
WHERE LogTimestamp >= @Since AND ServiceStatus <> 'RUNNING'
ORDER BY LogTimestamp DESC, WatchdogLogId DESC
"@
        Columns = @(
            @{ k='LogTimestamp'; l='Time'; t='dt' }, @{ k='LogLevel'; l='Level'; t='status' }, @{ k='ServiceStatus'; l='Status'; t='status' }
            @{ k='RestartAttempted'; l='Restart tried'; t='text' }, @{ k='RestartResult'; l='Restart result'; t='text' }
            @{ k='PortNumber'; l='Port'; t='text' }, @{ k='Message'; l='Message'; t='text' }
        )
    }

    return $defs
}

function Get-PortalReportList {
    $out = New-Object System.Collections.ArrayList
    $defs = Get-PortalReportDefinitions
    foreach ($id in $defs.Keys) {
        if ($defs[$id].ContainsKey('Hidden') -and $defs[$id].Hidden) { continue }
        [void]$out.Add(@{ id = [string]$id; group = [string]$defs[$id].Group; title = [string]$defs[$id].Title; description = [string]$defs[$id].Description })
    }
    return $out.ToArray()
}

function Get-PortalReportData {
    # Never throws. Returns a hashtable: success, status (HTTP code on failure), error, and on success
    # the report definition (title, columns, layout, chart keys) plus the rows.
    param(
        [Parameter(Mandatory=$true)][string]$ReportId,
        [int]$Days = 7
    )

    try {
        $defs = Get-PortalReportDefinitions
        if (-not $defs.Contains($ReportId)) {
            return @{ success = $false; status = 404; error = "Unknown report '$ReportId'" }
        }

        if (-not $script:DatabaseInitialized -and (Get-Command Initialize-ApplicationDatabaseIfAvailable -ErrorAction SilentlyContinue)) {
            [void](Initialize-ApplicationDatabaseIfAvailable)
        }
        if (-not $script:DatabaseInitialized -or -not $script:DatabaseConfig) {
            return @{ success = $false; status = 503; error = 'SQL Server logging is disabled or not reachable, so reports are not available right now.' }
        }

        if ($Days -lt 0 -or $Days -gt 3650) { $Days = 7 }
        $sinceUtc = if ($Days -eq 0) { [datetime]'2000-01-01' } else { (Get-Date).ToUniversalTime().AddDays(-$Days) }

        $def = $defs[$ReportId]
        $connection = $null
        $command = $null
        $adapter = $null
        $table = New-Object System.Data.DataTable
        try {
            $connection = New-Object System.Data.SqlClient.SqlConnection (Get-SqlConnectionString -Config $script:DatabaseConfig)
            $connection.Open()
            $command = $connection.CreateCommand()
            $command.CommandTimeout = 30
            $command.CommandText = [string]$def.Sql
            $parameter = $command.Parameters.Add('@Since', [System.Data.SqlDbType]::DateTime2)
            $parameter.Value = $sinceUtc
            $adapter = New-Object System.Data.SqlClient.SqlDataAdapter $command
            [void]$adapter.Fill($table)
        }
        finally {
            if ($adapter) { $adapter.Dispose() }
            if ($command) { $command.Dispose() }
            if ($connection) { $connection.Dispose() }
        }

        $rows = New-Object System.Collections.ArrayList
        foreach ($dataRow in $table.Rows) {
            $row = [ordered]@{}
            foreach ($column in $table.Columns) {
                $value = $dataRow[$column.ColumnName]
                if ($value -is [System.DBNull]) { $value = $null }
                elseif ($value -is [datetime]) { $value = ([datetime]::SpecifyKind($value, [System.DateTimeKind]::Utc)).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
                $row[$column.ColumnName] = $value
            }
            [void]$rows.Add($row)
        }

        $script:LastDatabaseError = $null
        $chartLabel = $null; if ($def.ContainsKey('ChartLabel')) { $chartLabel = [string]$def.ChartLabel }
        $chartValue = $null; if ($def.ContainsKey('ChartValue')) { $chartValue = [string]$def.ChartValue }
        $layout = 'table'; if ($def.ContainsKey('Layout')) { $layout = [string]$def.Layout }

        return @{
            success      = $true
            id           = $ReportId
            title        = [string]$def.Title
            description  = [string]$def.Description
            layout       = $layout
            chartLabel   = $chartLabel
            chartValue   = $chartValue
            columns      = @($def.Columns | ForEach-Object { @{ key = [string]$_.k; label = [string]$_.l; type = [string]$_.t } })
            rows         = $rows.ToArray()
            days         = $Days
            sinceUtc     = $sinceUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
            generatedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
    }
    catch {
        $script:LastDatabaseError = $_.Exception.Message
        return @{ success = $false; status = 500; error = ("Report query failed: " + $_.Exception.Message) }
    }
}
