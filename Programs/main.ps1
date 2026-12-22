# ============================================================
# main.ps1  -  InSpec Portal (concurrent edition)
#
# CONCURRENCY MODEL (read this before touching the request loop)
# ----------------------------------------------------------------
# The old version called $Listener.GetContext() and processed each
# request to completion, in the same thread, before accepting the
# next one - so simultaneous or back-to-back requests just queued
# up and were served one at a time.
#
# This version splits the work into three independent pieces:
#
#   1. ACCEPT LOOP (main thread)
#      Only ever does $Listener.GetContext() and hands the request
#      off to a runspace from $RunspacePool. It never does any real
#      work itself, so it can accept the next connection immediately
#      - this is what lets many requests "at the same time" and
#      "back to back" actually get serviced together.
#
#   2. REQUEST-HANDLER RUNSPACES ($RunspacePool, size = $MaxConcurrentRequests,
#      default 10)
#      Each incoming request runs $RequestHandlerScript on its own
#      thread from the pool. Up to $MaxConcurrentRequests requests
#      run truly in parallel; anything beyond that queues briefly
#      inside the pool (still far better than one-at-a-time).
#      Fast endpoints (/, /help, /api/reports, /api/report/*,
#      /api/download/*, /api/config, /api/report-status/*) all run
#      here and typically return in well under a second.
#
#   3. THE INSPEC JOB QUEUE (one dedicated worker runspace)
#      /api/run-process-report does NOT run InSpec inline anymore.
#      It enqueues a job and returns immediately with a jobId, so it
#      never blocks the pool or the caller. A single dedicated
#      worker thread drains that queue one job at a time and is the
#      ONLY thing that ever calls Invoke-ProcessReport.
#
#      This is deliberate, not a bottleneck we forgot to remove:
#      every InSpec run writes into the SAME shared report folder
#      and then trims that folder down to the 3 newest files. If
#      two scans ran at once, the trim step and the "wait for the
#      file to release" step could race and delete/corrupt each
#      other's freshly-written report. Serializing InSpec runs
#      keeps that logic correct while everything else in the app
#      (browsing, listing, downloading, starting another scan)
#      stays fully concurrent. The front end polls
#      /api/report-status/{jobId} to find out when its scan is done.
#
# Per-session state: /api/config used to write into a handful of
# $script: variables shared by literally every request. That's not
# safe once multiple requests run at once, so target
# server/username/password are now stored in a thread-safe
# ConcurrentDictionary keyed by a "sid" cookie issued to the
# browser on first contact - each browser/session gets its own
# configured target, and configuring one session can never bleed
# into another session's scan or report listing.
# ============================================================

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---- Paths needed by logging (must exist BEFORE Initialize-Logging runs) ----
$Global:AppLogDir = Join-Path $ScriptDir "logs"
$Global:DatabaseConfigPath = Join-Path (Split-Path -Parent $ScriptDir) "Config\database.json"

# ---- Logging setup ----
# Logging.ps1 dot-sources Database.ps1 at script level, so the SQL Server
# functions exist in this scope. Every log line is written to the local file
# (logs\app_yyyyMMdd.log), dbo.ApplicationLogs and dbo.WatchdogLogs, and the
# INSERT payload is printed on the console before each database write.
. (Join-Path $ScriptDir "Logging.ps1")
Initialize-Logging

Add-Type -AssemblyName System.Web

# ---- Startup configuration ----
$DefaultComputerName    = if ($env:Testserver_COMPUTER_NAME) { $env:Testserver_COMPUTER_NAME } else { "Testserver" }
# No hard-coded fallbacks for credentials: if the environment variables are
# not set these stay empty and the person using the portal must enter them
# in the form (they are kept in memory for that browser session only).
$DefaultUsername        = if ($env:Testserver_USERNAME)      { $env:Testserver_USERNAME }      else { "" }
$DefaultPassword        = if ($env:Testserver_PASSWORD)      { $env:Testserver_PASSWORD }      else { "" }
$ReportPath             = if ($env:Testserver_REPORT_PATH)   { $env:Testserver_REPORT_PATH }   else { "C:\inspec\reports" }
$PORT                   = if ($env:PORT)                     { [int]$env:PORT }                else { 5000 }

# How many requests the app can genuinely serve in parallel. 10 is the
# floor this app is required to meet; bump via $env:MAX_CONCURRENT_REQUESTS
# if you need more headroom.
$MaxConcurrentRequests  = if ($env:MAX_CONCURRENT_REQUESTS) { [int]$env:MAX_CONCURRENT_REQUESTS } else { 10 }
if ($MaxConcurrentRequests -lt 10) { $MaxConcurrentRequests = 10 }

# ============================================================
# Business-logic / HTTP-helper functions.
# All of these are pure functions of their parameters now (no more
# reads/writes of shared $script: state) so they are safe to run
# from any thread - the request-handler pool, the InSpec worker
# thread, or the main thread - without stepping on each other.
# ============================================================

function Get-AutomateSettings {
    # Chef/InSpec Automate login settings come from environment variables
    # only - nothing is stored in source code. Environment variables are
    # process-wide, so this works from any runspace/thread.
    #
    #   AUTOMATE_TOKEN   (required, secret) API token for `inspec automate login`
    #   AUTOMATE_URL     (optional) Automate server URL
    #   AUTOMATE_USER    (optional) Automate user name
    #   AUTOMATE_PROFILE (optional) compliance profile to run
    $token = $env:AUTOMATE_TOKEN
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "Environment variable AUTOMATE_TOKEN is not set. Set it for the account that runs the portal and restart the application."
    }

    # Reject characters that could break out of the command line used on the target server.
    if ($token -notmatch '^[A-Za-z0-9_\-\.=+/]+$') {
        throw "AUTOMATE_TOKEN contains unexpected characters."
    }

    $url     = if ($env:AUTOMATE_URL)     { $env:AUTOMATE_URL }     else { "https://automate.optum.com" }
    $user    = if ($env:AUTOMATE_USER)    { $env:AUTOMATE_USER }    else { "optumcompliance" }
    $profileName = if ($env:AUTOMATE_PROFILE) { $env:AUTOMATE_PROFILE } else { "compliance://optumcompliance/optum_windows_standard_profile" }

    foreach ($pair in @(@('AUTOMATE_URL',$url), @('AUTOMATE_USER',$user), @('AUTOMATE_PROFILE',$profileName))) {
        if ($pair[1] -notmatch '^[A-Za-z0-9_\-\.:/@]+$') { throw "$($pair[0]) contains unexpected characters." }
    }

    return @{ Token = $token; Url = $url; User = $user; Profile = $profileName }
}

function Get-TestserverCredential {
    param(
        [string]$Username,
        [string]$Password
    )

    $securePassword = ConvertTo-SecureString $Password -AsPlainText -Force

    return New-Object System.Management.Automation.PSCredential (
        $Username,
        $securePassword
    )
}

function Test-TestserverConnection {
    param(
        [string]$ComputerName,
        [string]$Username,
        [string]$Password,
        [string]$ReportPath
    )

    try {

        $credential = Get-TestserverCredential -Username $Username -Password $Password

        $result = Invoke-Command `
            -ComputerName $ComputerName `
            -Credential $credential `
            -ArgumentList $ReportPath `
            -ErrorAction Stop `
            -ScriptBlock {

                param($Path)

                if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }

                [PSCustomObject]@{
                    User       = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
                    PathExists = Test-Path $Path
                    HtmlCount  = @(
                        Get-ChildItem -Path $Path -Filter "*.html" -ErrorAction SilentlyContinue
                    ).Count
                }
            }

        Write-Host "Testserver connection OK. RemoteUser=$($result.User), PathExists=$($result.PathExists), HtmlCount=$($result.HtmlCount)"

        return $true
    }
    catch {

        Write-Host "Testserver connection FAILED: $_"

        return $false
    }
}

function Get-ReportsList {
    param(
        [string]$ComputerName,
        [string]$Username,
        [string]$Password,
        [string]$ReportPath
    )

    try {

        Write-Host "Listing reports from $ComputerName $ReportPath"

        $credential = Get-TestserverCredential -Username $Username -Password $Password

        $reports = Invoke-Command `
            -ComputerName $ComputerName `
            -Credential $credential `
            -ArgumentList $ReportPath `
            -ErrorAction Stop `
            -ScriptBlock {

                param($Path)

                if (Test-Path $Path) {

                    Get-ChildItem -Path $Path -Filter "*.html" |
                        Select-Object Name, Length, LastWriteTime
                }
                else {

                    @()
                }
            }

        return @($reports)
    }
    catch {

        Write-Error "Failed to retrieve reports: $_"

        return $null
    }
}

function Test-ValidReportFilename {

    param(
        [string]$Filename
    )

    if ([string]::IsNullOrWhiteSpace($Filename)) {
        return $false
    }

    if ((Split-Path -Leaf $Filename) -ne $Filename) {
        return $false
    }

    return $Filename -like "*.html"
}

function Get-ReportContent {
    param(
        [string]$ComputerName,
        [string]$Username,
        [string]$Password,
        [string]$ReportPath,
        [string]$Filename
    )

    try {

        Write-Host "Fetching report from $ComputerName $ReportPath $Filename"

        $credential = Get-TestserverCredential -Username $Username -Password $Password

        $content = Invoke-Command `
            -ComputerName $ComputerName `
            -Credential $credential `
            -ArgumentList $ReportPath, $Filename `
            -ErrorAction Stop `
            -ScriptBlock {

                param($Path, $File)

                $fullPath = Join-Path $Path $File

                if (Test-Path $fullPath) {

                    Get-Content -Path $fullPath -Raw -Encoding UTF8
                }
                else {

                    $null
                }
            }

        if ($null -ne $content) {

            return $content -join "`n"
        }

        return $null
    }
    catch {

        Write-Error "Failed to retrieve report '$Filename': $_"

        return $null
    }
}

function Download-Report {
    param(
        [string]$ComputerName,
        [string]$Username,
        [string]$Password,
        [string]$ReportPath,
        [string]$Filename,
        [System.Net.HttpListenerResponse]$Response
    )

    try {

        $credential = Get-TestserverCredential -Username $Username -Password $Password

        $bytes = Invoke-Command `
            -ComputerName $ComputerName `
            -Credential $credential `
            -ArgumentList $ReportPath, $Filename `
            -ErrorAction Stop `
            -ScriptBlock {

                param($Path, $File)

                $fullPath = Join-Path $Path $File

                if (Test-Path $fullPath) {

                    [System.IO.File]::ReadAllBytes($fullPath)

                } else {

                    $null
                }
            }

        if ($bytes) {

            $Response.StatusCode = 200
            $Response.ContentType = "application/octet-stream"

            $Response.AddHeader(
                "Content-Disposition",
                "attachment; filename=$Filename"
            )

            $Response.ContentLength64 = $bytes.Length
            $Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $Response.OutputStream.Close()
            Update-LogContext -ContentLength ([int64]$bytes.Length) -SuccessFlag $true
            Write-Log -Level "INFO" -Message "Report download completed: $Filename"

            return $true
        }

        Update-LogContext -ContentLength 0 -SuccessFlag $false -ErrorMessage "Report not found"
        return $false
    }
    catch {

        Update-LogContext -SuccessFlag $false -ErrorMessage ([string]$_.Exception.Message)
        Write-Error $_
        return $false
    }
}

function Invoke-ProcessReport {
    # Runs exactly one InSpec scan end-to-end and returns
    # @{ Success = $true/$false; Error = <message or $null> }.
    #
    # IMPORTANT: this function is only ever called from the single
    # dedicated InSpec worker thread (see the worker script block
    # below) - it is intentionally never called directly from a
    # request-handler runspace, so two scans can never run at once
    # and race on the shared report folder.
    param(
        [string]$ComputerName,
        [string]$Username,
        [string]$Password,
        [string]$ReportPath,
        [string]$ScriptDir,
        [string]$JobId = $null
    )

    try {

        Set-LogContext -JobId $JobId -ServerName $ComputerName -UserName $Username -ReportPath $ReportPath
        $credential = Get-TestserverCredential -Username $Username -Password $Password

        # Automate token/URL/user/profile come from environment variables.
        # Fails fast with a clear message if AUTOMATE_TOKEN is missing.
        $automate = Get-AutomateSettings

        # Runs the scan itself (login/exec) plus the file-count trim. Report
        # FORMATTING is intentionally NOT done here - see the separate
        # Invoke-Command -FilePath call below, which runs
        # scripts\format_report.ps1 on the target so there's exactly one
        # copy of the formatting logic instead of two.
        $scanInfo = Invoke-Command `
            -ComputerName $ComputerName `
            -Credential $credential `
            -ArgumentList $ReportPath, $automate.Token, $automate.Url, $automate.User, $automate.Profile `
            -ErrorAction Stop `
            -ScriptBlock {

                param($ConfiguredReportPath, $AutomateToken, $AutomateUrl, $AutomateUser, $AutomateProfile)

                $reportDir = $ConfiguredReportPath

                New-Item -ItemType Directory -Path $reportDir -Force | Out-Null

                $hostname = $env:COMPUTERNAME
                $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"

                $reportPath = Join-Path $reportDir "$hostname`_$timestamp.html"

                Write-Host "========================================"
                Write-Host "Computer      : $env:COMPUTERNAME"
                Write-Host "User          : $(whoami)"
                Write-Host "Profile       : $env:USERPROFILE"
                Write-Host "ReportDir     : $reportDir"
                Write-Host "ReportPath    : $reportPath"
                Write-Host "========================================"

                Remove-Item "$env:USERPROFILE\.inspec\cache" `
                    -Recurse `
                    -Force `
                    -ErrorAction SilentlyContinue

                # ============================================================
                # Check Pending Windows Reboot
                # ============================================================

                Write-Host ""
                Write-Host "CHECKING PENDING REBOOT"
                Write-Host "========================================"

                $PendingReboot = $false

                if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
                    $PendingReboot = $true
                }

                if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
                    $PendingReboot = $true
                }

                if ($PendingReboot) {
                    Write-Host "[FAIL] Windows reboot is pending."
                    Write-Host "Recommendation: Restart the server before running compliance scans."
                }
                else {
                    Write-Host "[PASS] No pending reboot detected."
                }

                if (-not (Test-Path "C:\opscode\chef\bin\inspec")) {
                    throw "InSpec not found at C:\opscode\chef\bin\inspec"
                }

                Write-Host ""
                Write-Host "INSPEC VERSION TEST"
                Write-Host "========================================"

                $versionOutput = cmd.exe /c `
                    "C:\opscode\chef\bin\inspec version" 2>&1

                Write-Host $versionOutput

            # Step 1: Login
                # Token is passed in from the portal (environment variable) - never hard-coded
                # and never written to the logs. Do NOT Write-Host $loginCmd.
                $loginCmd = "C:\opscode\chef\bin\inspec automate login $AutomateUrl --user=$AutomateUser --token=$AutomateToken --chef-license=accept-silent"
                $loginOutput = cmd.exe /c $loginCmd 2>&1
                # Safety net: make sure the token can never appear in logs even if InSpec echoes it.
                $loginOutput = ($loginOutput | Out-String) -replace [regex]::Escape($AutomateToken), '********'
                $loginExitCode = $LASTEXITCODE
                Write-Host "LOGIN EXIT CODE:"
                Write-Host $loginExitCode
                Write-Host "LOGIN OUTPUT:"
                Write-Host $loginOutput

            # Step 2: Run the profile
                #$execCmd = "`"C:\opscode\chef\bin\inspec`" exec compliance://optumcompliance/optum_windows_standard_profile --reporter html:$reportPath"
                $execCmd = "C:\opscode\chef\bin\inspec exec $AutomateProfile --chef-license=accept-silent --reporter html:$reportPath"
                $execOutput = cmd.exe /c $execCmd 2>&1
                Write-Host "RAW EXEC COMMAND:"
                Write-Host $execCmd
                $execExitCode = $LASTEXITCODE
                Write-Host "EXEC EXIT CODE:"
                Write-Host $execExitCode
                Write-Host "EXEC OUTPUT:"
                Write-Host $execOutput
                Write-Host "REPORT EXISTS:"
                Write-Host (Test-Path $reportPath)

                if (Test-Path $reportPath) {

                    Get-Item $reportPath |
                        Format-List FullName,Length,LastWriteTime |
                        Out-String | Write-Host
                    }

                # NOTE: formatting/branding of the report is done OUTSIDE this
                # scriptblock, by main.ps1 calling scripts\format_report.ps1
                # directly against $reportPath after this Invoke-Command
                # returns - see below. That keeps a single source of truth
                # for the formatting rules instead of duplicating them here.

                Start-Sleep -Seconds 3

                Write-Host ""
                Write-Host "FILES FOUND IN REPORT DIR"
                Write-Host "========================================"

                Get-ChildItem $reportDir -ErrorAction SilentlyContinue |
                    Select-Object Name, Length, LastWriteTime |
                    Format-Table -AutoSize |
                    Out-String | Write-Host

                if (-not (Test-Path $reportPath)) {

                    Write-Host ""
                    Write-Host "EXPECTED REPORT NOT FOUND"
                    Write-Host $reportPath

                    throw "Report was not generated. Check COMMAND OUTPUT above."
                }

                $files = Get-ChildItem $reportDir -Filter "*.html" |
                    Sort-Object LastWriteTime -Descending

                if ($files.Count -gt 3) {

                    $files |
                        Select-Object -Skip 3 |
                        Remove-Item -Force
                }

                # Single, explicit return value for the caller - nothing else
                # in this scriptblock writes to the success/output stream
                # (everything else goes through Write-Host), so this is the
                # only object $scanInfo will contain.
                [PSCustomObject]@{
                    ReportPath = $reportPath
                    Hostname   = $hostname
                    ReportDir  = $reportDir
                    PendingReboot  = $PendingReboot
                }
            }

        if ($scanInfo -and $scanInfo.ReportPath) {
            $reportFileName = Split-Path -Leaf ([string]$scanInfo.ReportPath)
            Update-LogContext -ServerName ([string]$ComputerName) -ReportPath ([string]$scanInfo.ReportPath) -ReportFileName $reportFileName
        }

        if (-not $scanInfo -or -not $scanInfo.ReportPath) {
            Write-Host ""
            Write-Host "REBOOT STATUS"
            Write-Host "=============================="

            if ($scanInfo.PendingReboot) {
                Write-Host "Pending Reboot : YES"
            }
            else {
                Write-Host "Pending Reboot : NO"
            }
            throw "Report was not generated. Check COMMAND OUTPUT above."
        }

        # Step 3: Beautify / brand the generated HTML report.
        # This calls the standalone scripts\format_report.ps1 (the exact
        # same file you can run by hand - see README §2) directly on the
        # target server via Invoke-Command -FilePath, which sends that
        # local file's content over to run remotely. There is only one
        # copy of the formatting logic now; main.ps1 no longer duplicates
        # it inline.
        Write-Host ""
        Write-Host "FORMATTING REPORT"
        Write-Host "========================================"

        $formatScriptPath = Join-Path $ScriptDir "scripts\format_report.ps1"

        try {

            if (Test-Path $formatScriptPath) {

                Invoke-Command `
                    -ComputerName $ComputerName `
                    -Credential $credential `
                    -FilePath $formatScriptPath `
                    -ArgumentList $scanInfo.ReportPath, $scanInfo.Hostname, $scanInfo.PendingReboot `
                    -ErrorAction Stop |
                    Out-String | Write-Host

                Write-Host "Report formatted successfully: $($scanInfo.ReportPath)"
            }
            else {
                Write-Host "WARNING: format_report.ps1 not found at $formatScriptPath - skipping formatting."
            }
        }
        catch {

            # Formatting is cosmetic only - never fail the whole run because of it
            Write-Host "WARNING: Report formatting failed: $_"
        }

        Update-LogContext -SuccessFlag $true -ErrorMessage $null
        return @{ Success = $true; Error = $null }
    }
    catch {

        Update-LogContext -SuccessFlag $false -ErrorMessage ([string]$_.Exception.Message)

        $errorMessage = $_.Exception.Message

        Write-Error "Failed to generate InSpec report: $errorMessage"

        return @{ Success = $false; Error = $errorMessage }
    }
}

function Send-Response {

    param(
        [System.Net.HttpListenerResponse]$Response,
        [string]$Content,
        [string]$ContentType = "text/html",
        [int]$StatusCode = 200
    )

    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType

    $Response.Headers.Add("Access-Control-Allow-Origin", "*")
    $Response.Headers.Add("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
    $Response.Headers.Add("Access-Control-Allow-Headers", "*")

    $Buffer = [System.Text.Encoding]::UTF8.GetBytes($Content)

    $Response.ContentLength64 = $Buffer.Length
    $Response.OutputStream.Write($Buffer, 0, $Buffer.Length)
    $Response.OutputStream.Close()

    $responseSuccess = ($StatusCode -ge 200 -and $StatusCode -lt 400)
    $responseError = if ($responseSuccess) { $null } else { $Content }
    if ($responseError -and $responseError.Length -gt 4000) { $responseError = $responseError.Substring(0, 4000) }
    Update-LogContext -ContentLength ([int64]$Buffer.Length) -SuccessFlag $responseSuccess -ErrorMessage $responseError
    Write-Log -Level $(if ($responseSuccess) { "INFO" } else { "ERROR" }) -Message ("HTTP response sent with status code {0}" -f $StatusCode)
}

function Send-JsonResponse {

    param(
        [System.Net.HttpListenerResponse]$Response,
        [hashtable]$Body,
        [int]$StatusCode = 200
    )

    $json = $Body | ConvertTo-Json -Depth 10

    Send-Response `
        -Response $Response `
        -Content $json `
        -ContentType "application/json" `
        -StatusCode $StatusCode
}

function Get-IndexPage {
    param([string]$ScriptDir)

    $templatePath = Join-Path $ScriptDir "templates\index.html"

    if (Test-Path $templatePath) {
        return Get-Content $templatePath -Raw -Encoding UTF8
    }

    return "<html><body><h1>Template not found</h1></body></html>"
}

function Get-OrCreateSessionId {
    # Every browser gets its own "sid" cookie so /api/config, and
    # therefore which target server a scan/listing runs against, is
    # isolated per session instead of being one global that any
    # concurrent request could stomp on.
    param(
        [System.Net.HttpListenerRequest]$Request,
        [System.Net.HttpListenerResponse]$Response
    )

    $existing = $null
    try { $existing = $Request.Cookies["sid"] } catch { $existing = $null }

    if ($existing -and $existing.Value) {
        return $existing.Value
    }

    $newId = [guid]::NewGuid().ToString()

    $cookie = New-Object System.Net.Cookie("sid", $newId)
    $cookie.Path = "/"
    $Response.AppendCookie($cookie)

    return $newId
}

function Get-SessionConfig {
    # $ConfigStore is a ConcurrentDictionary shared by every request
    # thread - safe to read/write from many runspaces at once.
    param(
        $ConfigStore,
        [string]$Sid,
        [string]$DefaultComputerName,
        [string]$DefaultUsername,
        [string]$DefaultPassword
    )

    $cfg = $null
    if ($ConfigStore.TryGetValue($Sid, [ref]$cfg)) {
        return $cfg
    }

    return @{
        ComputerName = $DefaultComputerName
        Username     = $DefaultUsername
        Password     = $DefaultPassword
        ConfigSet    = $false
    }
}

# ============================================================
# Build the InitialSessionState shared by the request-handler
# runspace pool AND the dedicated InSpec worker runspace: every
# function above, plus the logging overrides, plus the shared
# thread-safe collections, get injected into each new runspace so
# they behave exactly like they would in the main runspace.
# ============================================================

function Build-InitialSessionState {
    param(
        [string[]]$FunctionNames,
        [hashtable]$Variables
    )

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()

    foreach ($name in $FunctionNames) {
        $def = Get-Item "function:$name" -ErrorAction SilentlyContinue
        if ($def) {
            $entry = New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry(
                $name, $def.Definition
            )
            $iss.Commands.Add($entry)
        }
    }

    foreach ($key in $Variables.Keys) {
        $varEntry = New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry(
            $key, $Variables[$key], $null
        )
        $iss.Variables.Add($varEntry)
    }

    return $iss
}

$SharedFunctionNames = @(
    'Write-Log', 'Write-Host', 'Write-Error', 'Set-LogContext', 'Update-LogContext', 'Clear-LogContext', 'Initialize-ApplicationDatabaseIfAvailable',
    'Get-EffectiveDatabaseConfigPath',
    # SQL Server module (Database.ps1) - must be injected into every runspace,
    # otherwise Write-ApplicationLogToDatabase does not exist there.
    'Get-DatabaseConfig', 'Get-DatabaseSetting', 'Get-SqlServerDataSource', 'Get-SqlConnectionString',
    'Initialize-Database', 'New-SqlParameter', 'Set-SqlParameterValue', 'ConvertTo-NullIfEmpty',
    'Write-DatabasePayloadToConsole', 'Write-DatabaseDebugLine', 'Get-DatabaseErrorLogFile',
    'Get-CurrentWindowsIdentityName', 'Write-DatabaseErrorToFile', 'Get-DatabaseCommandTimeout',
    'Invoke-DatabaseInsert', 'Limit-DatabaseText', 'Test-ShouldWriteLogToDatabase', 'Get-PortalServiceName', 'Get-PortalPortNumber',
    'Test-ApplicationLogsHasUserName', 'Invoke-ApplicationLogsInsert', 'Invoke-WatchdogLogsInsert', 'Write-LogRowsToDatabase',
    'Write-ApplicationLogToDatabase', 'Write-WatchdogLogToDatabase',
    'Test-DatabaseWrite', 'Test-DatabaseConnection', 'Get-LastDatabaseError',
    'Get-TestserverCredential', 'Get-AutomateSettings', 'Test-TestserverConnection',
    'Get-ReportsList', 'Test-ValidReportFilename', 'Get-ReportContent',
    'Download-Report', 'Invoke-ProcessReport',
    'Send-Response', 'Send-JsonResponse', 'Get-IndexPage',
    'Get-OrCreateSessionId', 'Get-SessionConfig',
    # Read-only SQL Server reports (Portal Reports section of the page)
    'Get-PortalReportDefinitions', 'Get-PortalReportList', 'Get-PortalReportData'
)

# ---- Shared, thread-safe state ----
# ConcurrentDictionary: per-session target-server config (see /api/config)
$Global:ConfigStore = [System.Collections.Concurrent.ConcurrentDictionary[string,hashtable]]::new()
# ConcurrentDictionary: jobId -> { state, success, error, createdAt }
$Global:JobStatus   = [System.Collections.Concurrent.ConcurrentDictionary[string,hashtable]]::new()
# BlockingCollection: queue of pending InSpec scan jobs, drained one at a time
$Global:JobQueue    = [System.Collections.Concurrent.BlockingCollection[hashtable]]::new()

$SharedVariables = @{
    ConfigStore          = $Global:ConfigStore
    JobStatus            = $Global:JobStatus
    JobQueue             = $Global:JobQueue
    ScriptDir            = $ScriptDir
    AppLogDir            = $Global:AppLogDir
    DatabaseConfigPath   = $Global:DatabaseConfigPath
    DefaultComputerName  = $DefaultComputerName
    DefaultUsername      = $DefaultUsername
    DefaultPassword      = $DefaultPassword
    ReportPath           = $ReportPath

    # Logging state required by functions injected into request/worker
    # runspaces. These variables must be explicitly present in the
    # InitialSessionState because the top-level Logging.ps1 assignments
    # are not re-executed when only the functions are injected.
    LogDir                = $script:LogDir
    LogRetentionDays      = $script:LogRetentionDays
    LogMutexName          = $script:LogMutexName
    LogContext            = @{}
    DatabaseLoggingEnabled = $false
    NextDatabaseRetryUtc  = [DateTime]::MinValue
    DatabaseRetrySeconds  = $script:DatabaseRetrySeconds
    DatabaseDebugInitReported = $false
    DatabaseConfig        = $null
    DatabaseInitialized   = $false
    LastDatabaseError     = $null
}

$InitialSessionState = Build-InitialSessionState -FunctionNames $SharedFunctionNames -Variables $SharedVariables

# ---- Request-handler runspace pool: this is what lets $MaxConcurrentRequests
# requests be served truly at the same time, with more queuing briefly
# inside the pool instead of blocking the whole server. ----
$RunspacePool = [runspacefactory]::CreateRunspacePool(1, $MaxConcurrentRequests, $InitialSessionState, $Host)
$RunspacePool.Open()

# ============================================================
# Request handler - runs on a pool thread, once per HTTP request.
# ============================================================

$RequestHandlerScript = {
    param(
        $Context,
        $ScriptDir, $ReportPath,
        $DefaultComputerName, $DefaultUsername, $DefaultPassword,
        $ConfigStore, $JobStatus, $JobQueue
    )

    $Request  = $Context.Request
    $Response = $Context.Response
    $url      = $Request.Url.LocalPath

    Set-LogContext -RequestMethod $Request.HttpMethod -Endpoint $url

    Write-Host "Request: $($Request.HttpMethod) $url [Thread:$([System.Threading.Thread]::CurrentThread.ManagedThreadId)]"

    try {

        $sid = Get-OrCreateSessionId -Request $Request -Response $Response
        Update-LogContext -SessionId $sid

        # Once this browser session has entered connection details, tag every
        # later request of the session with that user name (never the password).
        try {
            if ($ConfigStore.ContainsKey($sid) -and $ConfigStore[$sid].ConfigSet) {
                Update-LogContext -UserName ([string]$ConfigStore[$sid].Username)
            }
        } catch { }

        switch ($url) {

            "/" {

                $html = Get-IndexPage -ScriptDir $ScriptDir

                Send-Response `
                    -Response $Response `
                    -Content $html `
                    -ContentType "text/html"
            }

            "/help" {

                $helpPath = Join-Path $ScriptDir "templates\help.html"

                if (Test-Path $helpPath) {
                    $html = Get-Content $helpPath -Raw -Encoding UTF8
                    Send-Response `
                        -Response $Response `
                        -Content $html `
                        -ContentType "text/html"
                }
                else {
                    Send-Response `
                        -Response $Response `
                        -Content "Help page not found" `
                        -ContentType "text/plain" `
                        -StatusCode 404
                }
            }

            "/api/config" {
                $reader = New-Object IO.StreamReader($Request.InputStream)
                $body = $reader.ReadToEnd() | ConvertFrom-Json

                $ConfigStore[$sid] = @{
                    ComputerName = $body.computerName
                    Username     = $body.username
                    Password     = $body.password
                    ConfigSet    = $true
                }

                Update-LogContext -ServerName ([string]$body.computerName) -UserName ([string]$body.username) -SuccessFlag $true

                Send-JsonResponse -Response $Response -Body @{success=$true}
            }

            "/api/run-process-report" {

                $cfg = Get-SessionConfig -ConfigStore $ConfigStore -Sid $sid `
                    -DefaultComputerName $DefaultComputerName `
                    -DefaultUsername $DefaultUsername `
                    -DefaultPassword $DefaultPassword

                if (-not $cfg.ConfigSet) {
                    Send-JsonResponse -Response $Response -StatusCode 400 -Body @{success=$false;error="Config not set"}
                    break
                }

                Update-LogContext -ServerName ([string]$cfg.ComputerName) -UserName ([string]$cfg.Username)

                # Don't run InSpec here - enqueue it for the dedicated worker
                # thread and return immediately so this pool thread is free
                # for the next request straight away.
                $jobId = [guid]::NewGuid().ToString()
                Update-LogContext -JobId $jobId

                $JobStatus[$jobId] = @{
                    state     = "queued"
                    success   = $null
                    error     = $null
                    createdAt = (Get-Date).ToString("o")
                }

                $JobQueue.Add(@{
                    Id           = $jobId
                    ComputerName = $cfg.ComputerName
                    Username     = $cfg.Username
                    Password     = $cfg.Password
                    ReportPath   = $ReportPath
                    ScriptDir    = $ScriptDir
                })

                Write-Host "Queued InSpec job $jobId for $($cfg.ComputerName) (session $sid)"

                Send-JsonResponse -Response $Response -StatusCode 202 -Body @{
                    success = $true
                    jobId   = $jobId
                    status  = "queued"
                }
            }

            { $_ -match "^/api/report-status/([0-9a-fA-F-]+)$" } {

                $m = [regex]::Match($url, "^/api/report-status/([0-9a-fA-F-]+)$")
                $jobId = $m.Groups[1].Value
                Update-LogContext -JobId $jobId

                $status = $null
                if ($JobStatus.TryGetValue($jobId, [ref]$status)) {
                    Send-JsonResponse -Response $Response -Body @{
                        success   = $true
                        jobId     = $jobId
                        state     = $status.state
                        result    = $status.success
                        error     = $status.error
                        createdAt = $status.createdAt
                    }
                }
                else {
                    Send-JsonResponse -Response $Response -StatusCode 404 -Body @{
                        success = $false
                        error   = "Unknown job id"
                    }
                }
            }

            { $_ -match "^/api/db-report(/[a-z0-9-]+)?$" } {
                # Read-only reports built from dbo.ApplicationLogs / dbo.WatchdogLogs.
                #   GET /api/db-report              -> list of reports
                #   GET /api/db-report/<id>?days=N  -> one report (days=0 means all time)
                $dbReportMatch = [regex]::Match($url, "^/api/db-report(?:/([a-z0-9-]+))?$")
                $dbReportId = $dbReportMatch.Groups[1].Value

                if ([string]::IsNullOrWhiteSpace($dbReportId)) {
                    Send-JsonResponse -Response $Response -Body @{
                        success = $true
                        reports = @(Get-PortalReportList)
                    }
                }
                else {
                    $dbReportDays = 7
                    $dbReportDaysRaw = [string]$Request.QueryString['days']
                    if ($dbReportDaysRaw -match '^\d{1,4}$') { $dbReportDays = [int]$dbReportDaysRaw }

                    $dbReport = Get-PortalReportData -ReportId $dbReportId -Days $dbReportDays

                    if ($dbReport.success) {
                        Send-JsonResponse -Response $Response -Body $dbReport
                    }
                    else {
                        Send-JsonResponse -Response $Response -StatusCode ([int]$dbReport.status) -Body @{
                            success = $false
                            error   = [string]$dbReport.error
                        }
                    }
                }
            }

            "/api/reports" {

                $cfg = Get-SessionConfig -ConfigStore $ConfigStore -Sid $sid `
                    -DefaultComputerName $DefaultComputerName `
                    -DefaultUsername $DefaultUsername `
                    -DefaultPassword $DefaultPassword

                Update-LogContext -ServerName ([string]$cfg.ComputerName) -ReportPath $ReportPath

                $reports = Get-ReportsList `
                    -ComputerName $cfg.ComputerName -Username $cfg.Username -Password $cfg.Password `
                    -ReportPath $ReportPath

                if ($null -ne $reports) {

                    Send-JsonResponse `
                        -Response $Response `
                        -Body @{
                            success = $true
                            reports = @($reports)
                        }
                }
                else {

                    Send-JsonResponse `
                        -Response $Response `
                        -StatusCode 500 `
                        -Body @{
                            success = $false
                            error   = "Failed to retrieve reports"
                        }
                }
            }

            { $_ -match "^/api/download/(.+)$" } {

                $downloadMatch = [regex]::Match(
                    $url,
                    "^/api/download/(.+)$"
                )

                $filename = [System.Web.HttpUtility]::UrlDecode(
                    $downloadMatch.Groups[1].Value
                )

                if (-not (Test-ValidReportFilename -Filename $filename)) {

                    Send-Response `
                        -Response $Response `
                        -Content "Invalid report filename" `
                        -ContentType "text/plain" `
                        -StatusCode 400

                    break
                }

                $cfg = Get-SessionConfig -ConfigStore $ConfigStore -Sid $sid `
                    -DefaultComputerName $DefaultComputerName `
                    -DefaultUsername $DefaultUsername `
                    -DefaultPassword $DefaultPassword

                Update-LogContext -ServerName ([string]$cfg.ComputerName) -ReportFileName $filename -ReportPath $ReportPath

                $result = Download-Report `
                    -ComputerName $cfg.ComputerName -Username $cfg.Username -Password $cfg.Password `
                    -ReportPath $ReportPath `
                    -Filename $filename `
                    -Response $Response

                if (-not $result) {

                     Send-Response `
                        -Response $Response `
                        -Content "Report not found" `
                        -ContentType "text/plain" `
                        -StatusCode 404
                    }
                }

            { $_ -match "^/api/report/(.+)$" } {

                $reportMatch = [regex]::Match($url, "^/api/report/(.+)$")

                $filename = [System.Web.HttpUtility]::UrlDecode(
                    $reportMatch.Groups[1].Value
                )

                Write-Host "Requested File: $filename"

                if (-not (Test-ValidReportFilename -Filename $filename)) {

                    Send-Response `
                        -Response $Response `
                        -Content "Invalid report filename" `
                        -ContentType "text/plain" `
                        -StatusCode 400

                    break
                }

                $cfg = Get-SessionConfig -ConfigStore $ConfigStore -Sid $sid `
                    -DefaultComputerName $DefaultComputerName `
                    -DefaultUsername $DefaultUsername `
                    -DefaultPassword $DefaultPassword

                Update-LogContext -ServerName ([string]$cfg.ComputerName) -ReportFileName $filename -ReportPath $ReportPath

                $content = Get-ReportContent `
                    -ComputerName $cfg.ComputerName -Username $cfg.Username -Password $cfg.Password `
                    -ReportPath $ReportPath `
                    -Filename $filename

                Write-Host "Content Length: $($content.Length)"
                if ($null -ne $content) {
                    Update-LogContext -ContentLength ([int64]([System.Text.Encoding]::UTF8.GetByteCount([string]$content))) -SuccessFlag $true
                }
                else {
                    Update-LogContext -ContentLength 0 -SuccessFlag $false -ErrorMessage "Report not found"
                }

                if ($null -ne $content) {

                    Send-Response `
                        -Response $Response `
                        -Content $content `
                        -ContentType "text/html; charset=utf-8"
                }
                else {

                    Write-Host "Get-ReportContent returned NULL"

                    Send-Response `
                        -Response $Response `
                        -Content "Report not found" `
                        -ContentType "text/plain" `
                        -StatusCode 404
                }
            }

            default {

                Send-Response `
                    -Response $Response `
                    -Content "Not Found" `
                    -ContentType "text/plain" `
                    -StatusCode 404
            }
        }
    }
    catch {

        Update-LogContext -SuccessFlag $false -ErrorMessage ([string]$_.Exception.Message)
        Write-Error "Error processing request: $_"

        try {
            Send-Response `
                -Response $Response `
                -Content "Internal Server Error" `
                -ContentType "text/plain" `
                -StatusCode 500
        } catch { }
    }
}

# ============================================================
# Dedicated InSpec worker: one runspace, one thread, running for
# the lifetime of the app. It blocks on JobQueue.GetConsumingEnumerable()
# and processes exactly one job at a time - this is what keeps
# concurrent scan requests from racing on the shared report folder,
# while everything else in the app stays fully parallel.
# ============================================================

$InspecWorkerScript = {
    param($JobQueue, $JobStatus)

    Write-Host "InSpec job worker started [Thread:$([System.Threading.Thread]::CurrentThread.ManagedThreadId)]"

    foreach ($job in $JobQueue.GetConsumingEnumerable()) {

        Set-LogContext -JobId $job.Id -ServerName $job.ComputerName -UserName $job.Username -ReportPath $job.ReportPath
        Write-Host "InSpec job $($job.Id) starting for $($job.ComputerName)"

        $JobStatus[$job.Id] = @{
            state     = "running"
            success   = $null
            error     = $null
            createdAt = $JobStatus[$job.Id].createdAt
        }

        try {
            $result = Invoke-ProcessReport `
                -ComputerName $job.ComputerName `
                -Username $job.Username `
                -Password $job.Password `
                -ReportPath $job.ReportPath `
                -ScriptDir $job.ScriptDir `
                -JobId $job.Id

            $JobStatus[$job.Id] = @{
                state     = "done"
                success   = $result.Success
                error     = $result.Error
                createdAt = $JobStatus[$job.Id].createdAt
            }

            Write-Host "InSpec job $($job.Id) finished. Success=$($result.Success)"

            # Housekeeping: finished jobs older than 24h are dropped so the
            # in-memory job table does not grow forever.
            foreach ($key in @($JobStatus.Keys)) {
                try {
                    $old = $JobStatus[$key]
                    if ($old.state -eq 'done' -and ([datetime]::Parse([string]$old.createdAt) -lt (Get-Date).AddHours(-24))) {
                        $removed = $null
                        [void]$JobStatus.TryRemove($key, [ref]$removed)
                    }
                } catch { }
            }
        }
        catch {
            $JobStatus[$job.Id] = @{
                state     = "done"
                success   = $false
                error     = $_.Exception.Message
                createdAt = $JobStatus[$job.Id].createdAt
            }

            Write-Error "InSpec job $($job.Id) threw unexpectedly: $_"
        }
    }

    Write-Host "InSpec job worker exiting."
}

$InspecWorkerRunspace = [runspacefactory]::CreateRunspace($InitialSessionState)
$InspecWorkerRunspace.Open()

$InspecWorkerPS = [powershell]::Create()
$InspecWorkerPS.Runspace = $InspecWorkerRunspace
[void]$InspecWorkerPS.AddScript($InspecWorkerScript).AddArgument($Global:JobQueue).AddArgument($Global:JobStatus)
$InspecWorkerHandle = $InspecWorkerPS.BeginInvoke()

# ============================================================
# HTTP listener + accept loop.
# The accept loop itself does almost nothing per request - it just
# grabs the connection and dispatches it to the runspace pool, then
# immediately goes back to accepting the next one. This is what
# lets $MaxConcurrentRequests requests be serviced at once, and lets
# back-to-back requests be picked up without waiting on each other.
# ============================================================

$Listener = New-Object System.Net.HttpListener

$Listener.Prefixes.Add("http://+:$PORT/")

try {
    $Listener.Start()
}
catch {
    # Typical causes: port already in use, or not running as Administrator.
    # Log it (file + database) so a hidden/auto-started run is not a silent failure.
    Write-Error "Could not start the web server on port ${PORT}: $($_.Exception.Message)"
    exit 1
}

Write-Log -Level "INFO" -Message "===== APPLICATION STARTED (PID:$PID) ====="
Write-Host "PowerShell Web Server started on http://localhost:$PORT"
Write-Host "Max concurrent requests: $MaxConcurrentRequests (runspace pool)"
Write-Host "InSpec scans are serialized through one dedicated worker thread"

Write-Host "Testserver_COMPUTER_NAME(default)=$DefaultComputerName"
Write-Host "Testserver_USERNAME(default)=$DefaultUsername"
Write-Host "Testserver_REPORT_PATH=$ReportPath"
Write-Host "Testserver_PASSWORD(default)=$(if ($DefaultPassword) { 'set' } else { 'not set' })"
Write-Host "AUTOMATE_TOKEN=$(if ($env:AUTOMATE_TOKEN) { 'set' } else { 'NOT SET - scans will fail until it is configured' })"

Write-Host "Press Ctrl+C to stop the server"

# Tracks in-flight request-handler PowerShell instances so we can
# EndInvoke/Dispose them once they finish, without ever blocking the
# accept loop itself to do it.
$ActiveRequests = [System.Collections.Generic.List[object]]::new()

function Clear-CompletedRequests {
    param([System.Collections.Generic.List[object]]$ActiveRequests)

    for ($i = $ActiveRequests.Count - 1; $i -ge 0; $i--) {

        $entry = $ActiveRequests[$i]

        if ($entry.AsyncResult.IsCompleted) {

            try { $entry.PS.EndInvoke($entry.AsyncResult) } catch { Write-Host "Request handler error: $_" }

            $entry.PS.Dispose()
            $ActiveRequests.RemoveAt($i)
        }
    }
}

try {

    while ($Listener.IsListening) {

        # Only blocking call in this loop - accept the next connection.
        $Context = $Listener.GetContext()

        Clear-CompletedRequests -ActiveRequests $ActiveRequests

        $ps = [powershell]::Create()
        $ps.RunspacePool = $RunspacePool

        [void]$ps.AddScript($RequestHandlerScript).
            AddArgument($Context).
            AddArgument($ScriptDir).
            AddArgument($ReportPath).
            AddArgument($DefaultComputerName).
            AddArgument($DefaultUsername).
            AddArgument($DefaultPassword).
            AddArgument($Global:ConfigStore).
            AddArgument($Global:JobStatus).
            AddArgument($Global:JobQueue)

        $asyncResult = $ps.BeginInvoke()

        $ActiveRequests.Add(@{ PS = $ps; AsyncResult = $asyncResult })
    }
}
finally {

    $Listener.Stop()

    # Let any in-flight requests finish, then clean them up.
    foreach ($entry in $ActiveRequests) {
        try { $entry.AsyncResult.AsyncWaitHandle.WaitOne(5000) | Out-Null } catch { }
        try { $entry.PS.EndInvoke($entry.AsyncResult) } catch { }
        $entry.PS.Dispose()
    }

    $Global:JobQueue.CompleteAdding()
    try { $InspecWorkerHandle.AsyncWaitHandle.WaitOne(5000) | Out-Null } catch { }
    try { $InspecWorkerPS.EndInvoke($InspecWorkerHandle) } catch { }
    $InspecWorkerPS.Dispose()
    $InspecWorkerRunspace.Close()

    $RunspacePool.Close()
    $RunspacePool.Dispose()

    Write-Log -Level "WARN" -Message "===== APPLICATION STOPPED (PID:$PID) ====="
    Write-Host "Server stopped"
}
