# ============================================================
# Uninstall-AutoStart.ps1
# Removes the scheduled task created by Install-AutoStart.ps1,
# and stops any currently running watchdog / app processes.
#
# RUN AS ADMINISTRATOR:
#   powershell.exe -ExecutionPolicy Bypass -File .\Uninstall-AutoStart.ps1
# ============================================================

#Requires -RunAsAdministrator

$TaskName = "InspecPortal-Watchdog"

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "Scheduled task '$TaskName' removed (if it existed)."

# Stop any running watchdog/app powershell processes started by this solution
try {
    $procs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match "Watchdog\.ps1|main\.ps1" }

    foreach ($p in $procs) {
        Write-Host "Stopping process PID $($p.ProcessId): $($p.CommandLine)"
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
} catch {
    Write-Host "Warning: could not enumerate/stop processes: $_"
}

Write-Host "Done. The app will no longer auto-start or auto-restart."
