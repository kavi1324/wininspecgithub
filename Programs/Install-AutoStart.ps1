# ============================================================
# Install-AutoStart.ps1
# Registers a Windows Task Scheduler task that:
#   - Starts Watchdog.ps1 automatically when Windows boots
#   - Watchdog.ps1 in turn starts main.ps1 if it isn't running,
#     and re-checks/restarts it every 30 seconds forever.
#
# Windows has no "cron"; Task Scheduler is the Windows
# equivalent, so that is what this uses.
#
# RUN THIS ONCE, AS ADMINISTRATOR:
#   powershell.exe -ExecutionPolicy Bypass -File .\Install-AutoStart.ps1
# ============================================================

#Requires -RunAsAdministrator

# By default the task runs as SYSTEM. If database.json uses Windows
# authentication (IntegratedSecurity=true), SQL Server then sees the COMPUTER
# account (DOMAIN\MACHINE$), which normally has no database access, so no
# logs reach SQL. Use -RunAsUser to run the task as a real account that
# already has access to the database (you will be asked for its password):
#   powershell.exe -ExecutionPolicy Bypass -File .\Install-AutoStart.ps1 -RunAsUser
#
# Other modes:
#   -RunAsUser   run as a real account, runs at boot even when nobody is logged on
#                (needs the account password; a company policy may block this).
#   -RunAtLogon  run as the CURRENT user, starts when that user logs on
#                (no password needed; the app is not running before logon).
param(
    [switch]$RunAsUser,
    [switch]$RunAtLogon
)

$TaskName   = "InspecPortal-Watchdog"
$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$Watchdog   = Join-Path $ScriptDir "Watchdog.ps1"

if (-not (Test-Path $Watchdog)) {
    throw "Watchdog.ps1 not found at $Watchdog"
}

# Remove any pre-existing task with the same name so this script is safely re-runnable
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Watchdog`"" `
    -WorkingDirectory $ScriptDir

# Trigger: at system startup (this is what makes it survive a reboot)
$trigger = New-ScheduledTaskTrigger -AtStartup

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit (New-TimeSpan -Days 0) `
    -MultipleInstances IgnoreNew

$description = "Keeps the InSpec Portal app running: starts it on boot, checks every 30s, auto-restarts it if it stops."

$registered = $false
try {
    if ($RunAsUser) {
        # Run as a real account (runs whether or not the user is logged on).
        $credential = Get-Credential -UserName ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -Message "Account that has access to the SQL Server logging database"
        if (-not $credential) { throw "No credentials were entered." }
        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $trigger `
            -Settings $settings `
            -User $credential.UserName `
            -Password $credential.GetNetworkCredential().Password `
            -RunLevel Highest `
            -Description $description `
            -ErrorAction Stop `
            | Out-Null
        Write-Host "Task will run as: $($credential.UserName)"
    }
    elseif ($RunAtLogon) {
        # Run as the current user in their own session; no password is stored.
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $me
        $principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $logonTrigger `
            -Principal $principal `
            -Settings $settings `
            -Description $description `
            -ErrorAction Stop `
            | Out-Null
        Write-Host "Task will run as: $me (starts when this user logs on)."
    }
    else {
        # Run as SYSTEM so it starts before any user logs in and keeps running regardless of session
        $principal = New-ScheduledTaskPrincipal `
            -UserId "SYSTEM" `
            -LogonType ServiceAccount `
            -RunLevel Highest

        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $trigger `
            -Principal $principal `
            -Settings $settings `
            -Description $description `
            -ErrorAction Stop `
            | Out-Null
        Write-Host "Task will run as: SYSTEM (SQL Server sees the computer account when IntegratedSecurity=true)."
    }
    $registered = $true
}
catch {
    Write-Host ""
    Write-Host "FAILED to register the scheduled task: $($_.Exception.Message)" -ForegroundColor Red
    if ($RunAsUser) {
        Write-Host "Typical causes of 'A specified logon session does not exist' (0x80070520):" -ForegroundColor Yellow
        Write-Host "  - wrong password or user name format (use DOMAIN\user)"
        Write-Host "  - not on the corporate network/VPN, so the domain controller cannot verify the account"
        Write-Host "  - company policy denies 'Log on as a batch job' for this account"
        Write-Host "Try:  .\Install-AutoStart.ps1 -RunAtLogon   (no password needed; starts at your logon)"
    }
}

if (-not $registered) {
    Write-Host "No task was registered. The previous task (if any) was removed by this script." -ForegroundColor Yellow
    return
}

Write-Host "Scheduled task '$TaskName' registered."
Write-Host "It will keep the app alive (checking every 30s)."
Write-Host ""
Write-Host "To start it immediately without rebooting, run:"
Write-Host "    Start-ScheduledTask -TaskName `"$TaskName`""
Write-Host ""
Write-Host "To check status:"
Write-Host "    Get-ScheduledTask -TaskName `"$TaskName`" | Get-ScheduledTaskInfo"
Write-Host ""
Write-Host "To remove it later, run Uninstall-AutoStart.ps1"

# Start it right now too, so the app comes up immediately
Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
Write-Host "Task started. Check Programs\logs\watchdog_*.log, app_*.log and database_errors_*.log for activity."
