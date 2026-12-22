# InSpec Portal - Microsoft SQL Server Logging Setup

## 1. Create the database and tables

Run these scripts in SQL Server Management Studio (SSMS), in this order:

1. `Database/001_create_watchdog_logs.sql`
2. `Database/002_create_application_logs.sql`
3. `Database/003_create_log_app_user.sql` (optional; run AFTER 001 and 002 so the grants find both tables)

The scripts create `windows_inspec_portal_db` if it does not exist and then create the tables:

- `dbo.WatchdogLogs`
- `dbo.ApplicationLogs`

No `MachineName`, `ProcessId`, or `CreatedAtUtc` columns are added to `WatchdogLogs`.

## 2. Configure the application

Edit `Config/database.json`.

For SQL authentication, use:

```json
{
  "Enabled": true,
  "Server": "10.20.30.40",
  "Port": 1433,
  "DatabaseName": "windows_inspec_portal_db",
  "Username": "inspec_portal_logger",
  "Password": "YOUR_REAL_PASSWORD",
  "IntegratedSecurity": false,
  "Encrypt": false,
  "TrustServerCertificate": true,
  "ConnectionTimeout": 10,
  "CommandTimeout": 10,
  "DatabaseRetrySeconds": 60
}
```

For Windows authentication, set `IntegratedSecurity` to `true` and leave `Username` and `Password` empty. DB Debug v5 is preconfigured with `wp000206768cls.ms.ds.uhc.com:1433`; verify this host/port in your environment. The Windows account launching the app must have SQL login and INSERT permissions.

## 3. Test SQL Server connectivity

Run:

`powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Programs\Test-DatabaseConnection.ps1`

The script does not print the password.

## 4. Runtime behavior

**Every log line is inserted into both tables: `dbo.ApplicationLogs` and `dbo.WatchdogLogs`**, and also written to the local `Programs\logs\*.log` fallback file.

- Application logs (`main.ps1`) fill `WatchdogLogs` as: ServiceName = `PortalServiceName` (default `InSpecPortal`), ServiceStatus = `RUNNING`, RestartAttempted = 0, RestartResult = `NONE`, PortNumber = `PortalPort` (default 5000), Message = the log message.
- Watchdog logs (`Watchdog.ps1`) fill `ApplicationLogs` with the watchdog's ProcessId/ThreadId and the Message prefixed with `[Watchdog] `.

**Console output before every database write.** Before a row is sent to SQL Server, the exact payload is printed to the console:

```
[DB-DEBUG] INSERT payload for dbo.ApplicationLogs: {...}
[DB-DEBUG] INSERT payload for dbo.WatchdogLogs: {...}
[DB-DEBUG] INSERT result for dbo.ApplicationLogs: RowsAffected=1
[DB-DEBUG] INSERT result for dbo.WatchdogLogs: RowsAffected=1
```

If an insert fails you see `[DB-DEBUG] INSERT FAILED for <table>: <reason>`. Optional settings in `database.json`: `DatabaseConsoleDebug` (true/false), `DatabaseConsoleMaxChars` (console truncation only; the full row is always inserted), `PortalServiceName`, `PortalPort`.

A SQL Server outage does not stop the application. The logger continues writing the local file and retries the database after `DatabaseRetrySeconds`.

## 5. No MySQL dependency

This version uses `System.Data.SqlClient`. Do not install or configure `MySql.Data.dll` for this project.

## Autostart (Task Scheduler) and database logging

`Install-AutoStart.ps1` registers a task that runs as **SYSTEM** by default. With `IntegratedSecurity: true` in `database.json`, SQL Server then sees the *computer account* (`DOMAIN\COMPUTERNAME$`), which usually has no access to the database. The portal then runs fine, but no rows reach `ApplicationLogs` or `WatchdogLogs`. Running the scripts manually works because they run as *your* account.

Fix with ONE of these:

1. **Run the task as a real user that has database access** (recommended):
   `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoStart.ps1 -RunAsUser`
   (you are asked for the account and its password). If it fails with *"A specified logon session does not exist"* (0x80070520), the password/format is wrong, the domain controller is unreachable (VPN?), or policy blocks batch logon. Then use:
   `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoStart.ps1 -RunAtLogon`
   (runs as the current user, no password needed, starts when that user logs on).
2. **Grant the computer account access**: edit and run `Database/005_grant_windows_account_example.sql`.
3. **Use SQL authentication**: set `IntegratedSecurity` to `false` and fill `Username` / `Password` in `database.json` (restrict file permissions).

Because a hidden task has no console, database failures are also written to
`Programs\logs\database_errors_YYYYMMDD.log`, including the Windows account the process ran as. Look there first if rows are missing.

## Controlling how many rows are created

The local `.log` files always receive every line. What goes into SQL Server is controlled in `Config\database.json`:

| Setting | Default | Meaning |
|---|---|---|
| `DatabaseLogMode` | `Summary` | `Summary` = WARN/ERROR lines always, one row per web request, scan-job lifecycle lines, no raw scan output. `Verbose` = every line (very many rows). |
| `DatabaseSkipEndpoints` | `/api/report-status`, `/favicon.ico` | Endpoints that are not stored (the browser polls report-status every 3 s while a scan runs). Errors on them are still stored. |
| `DatabaseMaxMessageChars` | `4000` | Longer messages are cut in the database (the full text stays in the local log file). `0` = no limit. |
| `WatchdogHeartbeatMinutes` | `60` | A healthy watchdog check is logged only when the state changes, then once per this many minutes. Failures and restarts are always logged. |

`Database/006_purge_old_logs.sql` deletes rows older than 30 days (edit `@RetentionDays`).

---

## Portal Reports (page section)

`templates/index.html` has a **Portal Reports** section (click *Show*). It reads the two log tables through the read-only endpoints
`GET /api/db-report` (list) and `GET /api/db-report/<id>?days=N` (N=0 = all time). No schema change is needed; the portal's
SQL login only needs `SELECT` on `dbo.ApplicationLogs` and `dbo.WatchdogLogs` (the existing grants already include it).
`/api/db-report` is in `DatabaseSkipEndpoints`, so opening reports does not add rows to the log tables.

| Group | Report | Source |
|---|---|---|
| Overview | Summary dashboard, Daily activity, Busiest hours | ApplicationLogs (+ WatchdogLogs restarts) |
| InSpec scans | Scan jobs, Scans by server, Failed scans | ApplicationLogs, grouped by JobId |
| Usage | Report views and downloads, Endpoint usage, Browser sessions | ApplicationLogs |
| Errors | Errors and warnings, Top errors | ApplicationLogs |
| Portal & watchdog | Portal starts/stops, Watchdog status summary, Downtime incidents, Watchdog event log | WatchdogLogs / ApplicationLogs |

Limits: only what is logged can be reported. `DatabaseLogMode=Summary` stores one row per request and the scan lifecycle lines; the
user name and InSpec control-level pass/fail results are not in the database (those stay in the saved HTML reports).
