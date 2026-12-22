# Windows InSpec Standards Portal

This is a self-contained PowerShell web app that lets someone remotely kick off a Chef InSpec compliance scan on a target Windows server, then browse, view, and download the HTML reports that come out of it — all from a browser. There's no IIS application pool, no ASP.NET runtime, no external web framework doing the heavy lifting. One PowerShell script hosts the whole thing.

---

## 1. What's in the project

```
Windows_Inspec_portal_running/
├── C_inetpub_HtmlReportsViewer/
│   └── web.config              IIS reverse-proxy config (see §3)
└── Pro/
    ├── main.ps1                 The app: HTTP server + JSON API + InSpec runner
    ├── Logging.ps1               Application logging to SQL Server + local fallback (dot-sourced by main.ps1)
    ├── Watchdog.ps1               Health-check / auto-restart loop
    ├── Install-AutoStart.ps1      Registers Watchdog as a boot-time Scheduled Task
    ├── Uninstall-AutoStart.ps1    Removes the Scheduled Task, stops processes
    ├── README.md                  This file
    ├── scripts/
    │   ├── get_report.ps1         Standalone helper: fetch one report's content remotely
    │   ├── list_reports.ps1       Standalone helper: list reports on the remote server
    │   └── format_report.ps1      Standalone helper: re-brand/format one HTML report by hand
    └── templates/
        └── index.html             The entire front-end UI (single HTML file, inline CSS/JS)
```

`scripts/get_report.ps1` and `scripts/list_reports.ps1` are handy little utilities you can run by hand for testing or ad-hoc use. `main.ps1` doesn't call them itself — it has its own versions of the same logic built in (`Get-ReportContent`, `Get-ReportsList`).

`scripts/format_report.ps1` is the exception: `main.ps1` now calls this exact file **directly** — via `Invoke-Command -FilePath` against the target server — as the final step of `Invoke-ProcessReport` (see §2 below), right after InSpec finishes generating the report and before the old-report cleanup step. There's only one copy of the formatting/branding logic in the whole project. You can still run the same script by hand against an existing/older report (e.g. `.\scripts\format_report.ps1 -ReportPath "C:\inspec\reports\SERVER01.html"`) without triggering a whole new scan.

---

## 2. How it actually works

`main.ps1` spins up a raw .NET `System.Net.HttpListener` on `http://+:$PORT/` (port **5000** by default). It serves the front end, exposes a small JSON API, and does all the real work against a **remote** target server over PowerShell Remoting (`Invoke-Command -ComputerName ... -Credential ...`).

In practice that means:

- The machine running `main.ps1` just needs WinRM connectivity to the target — nothing else.
- InSpec itself (`C:\opscode\chef\bin\inspec`) only has to live on the **target** server, not on the box hosting the portal.

### The API

| Method & path | Purpose |
|---|---|
| `GET /` | Serves `templates/index.html` |
| `GET /help` | Serves `templates/help.html` (if present) |
| `POST /api/config` | Saves `{ computerName, username, password }` for the **current browser session** (see §2a) |
| `GET /api/run-process-report` | **Queues** an InSpec scan against the session's configured target and returns `202 { success, jobId, status: "queued" }` immediately — it does not wait for the scan to finish |
| `GET /api/report-status/{jobId}` | Poll this to find out how a queued/running scan is doing: `{ success, jobId, state, result, error, createdAt }` where `state` is `queued`, `running`, or `done` |
| `GET /api/reports` | Lists `*.html` reports found in the target's report folder |
| `GET /api/report/{filename}` | Returns a report's raw HTML (used by the in-page viewer iframe) |
| `GET /api/download/{filename}` | Streams a report back as a file attachment |

`/api/config` has to be called first, with valid values, before `/api/run-process-report` will do anything — the app tracks this with a per-session `ConfigSet` flag and returns `400 Config not set` if you skip it.

### 2a. Concurrency — handling many requests at once

The original single-threaded `GetContext()` loop processed one request at a time, so simultaneous or back-to-back requests just queued up behind each other. `main.ps1` now runs on three moving parts instead:

1. **Accept loop (main thread).** Only ever calls `$Listener.GetContext()` and immediately hands the connection to a runspace pool, then goes straight back to accepting the next one.
2. **Request-handler runspace pool** (`$RunspacePool`, size = `$MaxConcurrentRequests`, **10 by default** — set `$env:MAX_CONCURRENT_REQUESTS` to raise it). Every request — `/`, `/help`, `/api/config`, `/api/reports`, `/api/report/*`, `/api/download/*`, `/api/report-status/*` — runs on its own thread from this pool, so up to 10 (or however many you configure) requests are served **truly at the same time**, and back-to-back requests are picked up without waiting on whatever came before them.
3. **One dedicated InSpec worker thread.** `/api/run-process-report` no longer runs InSpec inline — it enqueues a job onto a thread-safe queue and returns instantly with a `jobId`. A single background worker drains that queue **one job at a time** and is the only thing that ever actually runs InSpec. This is deliberate: every scan writes into the same shared report folder and then trims it down to the 3 newest files, so two scans running at once could race on that folder and delete or corrupt each other's freshly-written report. Serializing just the InSpec step keeps that safe while everything else in the app stays fully concurrent. The front end polls `/api/report-status/{jobId}` every few seconds until the job's `state` is `done`.

**Per-session config.** `/api/config` used to write into variables shared by *every* request, so two people using the tool at once could stomp on each other's target server/credentials. Each browser now gets a `sid` cookie on first contact, and `/api/config` stores that session's target server in a thread-safe dictionary keyed by `sid` — configuring one session's target can never bleed into another session's scan or report listing.

**Logging** (`Logging.ps1`) is unaffected by this — it already serializes file writes with a named mutex, so it's safe for every runspace/thread to log at the same time (see §5).

### What happens during a scan (`Invoke-ProcessReport` in `main.ps1`)

1. Connects to the target server using the configured credentials.
2. Clears the local InSpec cache (`~\.inspec\cache`) on the target.
3. Confirms InSpec is actually installed at `C:\opscode\chef\bin\inspec`.
4. Runs `inspec version` as a quick sanity check.
5. Runs the compliance profile against the target and writes a timestamped HTML report to the configured report path (`<hostname>_<yyyyMMdd_HHmmss>.html`).
6. Trims the report folder down to the 3 most recent `.html` files, then returns the new report's path/hostname back to `main.ps1`.
7. **Formats the report**, by calling `scripts/format_report.ps1` directly against the target server (`Invoke-Command -FilePath`). That script waits for InSpec to fully release the file, then rewrites it in place:
   - Enlarges/restyles the header bar and fixes its title positioning.
   - Centers the Passed/Failed/Skipped counters and moves the summary to the top right.
   - Replaces the default `RSpec Code Examples` title with a branded "Optum Windows Standards Report" header and a details table (Hostname, Profile, Profile Version, Operating System, OS Version, Generated On).
   - Relabels "Pending" results as "Skipped" throughout.

   This step runs after the file-count trim (see step 6) and is wrapped in its own `try/catch` in `main.ps1` — it's purely cosmetic, so if it fails for any reason, the scan is still considered successful and the raw report is left as-is.

---

## 3. Sitting behind IIS (`C_inetpub_HtmlReportsViewer/web.config`)

This `web.config` is meant to be dropped into an IIS site. Using the IIS **URL Rewrite** module, it forwards every request straight through to `http://localhost:5000/`:

```xml
<rule name="ReverseProxyToPowerShell" stopProcessing="true">
  <match url="(.*)" />
  <action type="Rewrite" url="http://localhost:5000/{R:1}" />
</rule>
```

That way the app can sit behind IIS — standard port 80/443, a real hostname, IIS-level TLS — while `main.ps1` still does all the actual work. IIS itself isn't running any app-specific code; it's just a doorway.

---

## 4. The front end (`templates/index.html`)

One HTML file, inline CSS and JS, no build step, no framework.

- **Run scan form** — Server Name / Username / Password. Submitting it calls `POST /api/config`, then `GET /api/run-process-report`, which returns a `jobId` right away; the page then polls `GET /api/report-status/{jobId}` every few seconds until the scan finishes. While that's happening, the report list/dropdown hides behind a loading spinner, the "Generate InSpec Report" button disables, and any report that's currently open closes with its selection cleared.
- **Report dropdown** — populated from `GET /api/reports` (newest filename first) after a scan finishes or when the page loads. Picking a report loads it into an iframe via `GET /api/report/{filename}`.
- **Download button** — sits next to the dropdown and turns **green** (`.ready`) only while a report is actually selected and showing in the viewer. It resets to black whenever:
  - nothing's selected in the dropdown,
  - the viewer gets closed via the ✕ button, or
  - a new scan starts (which clears the current selection/viewer anyway).
- **Close (✕) button** — hides the viewer, clears the dropdown selection, and resets the Download button back to black.
- **Stats bar** — shows the total report count and total size in KB once reports have loaded.

---

## 5. Logging

`Logging.ps1` is dot-sourced near the top of `main.ps1` and initialized with `Initialize-Logging`.

- Writes structured, timestamped, leveled application log lines to `Pro\logs\app_yyyyMMdd.log` as a local fallback/diagnostic trail.
- Writes the same structured application event to SQL Server `ApplicationLogs` when database logging is enabled and reachable.
- Quietly overrides `Write-Host` and `Write-Error` globally, so existing application activity is captured without requiring every existing call site to be rewritten.
- Request/job context is attached automatically where available: HTTP method, endpoint, job ID, server name, session ID, report file/path, response content length, success flag, and error message.
- Log files older than **15 days** are cleaned up automatically.
- Database failures never stop the application. Local logging remains active and database writes retry periodically.

### ApplicationLogs columns

The SQL Server table follows the structure requested for the application log:

- `ApplicationLogId`
- `LogTimestamp`
- `LogLevel`
- `ProcessId`
- `ThreadId`
- `RequestMethod`
- `Endpoint`
- `JobId`
- `ServerName`
- `SessionId`
- `ReportFileName`
- `ReportPath`
- `ContentLength`
- `SuccessFlag`
- `ErrorMessage`
- `Message`

No additional `MachineName` or `CreatedAtUtc` columns are included.

## 6. Watchdog, auto-restart, and auto-start

Windows doesn't have a direct equivalent of cron, so **Task Scheduler** is what gets used here to get the same "run at boot, keep it alive" behavior.

| File | Role |
|---|---|
| `Watchdog.ps1` | Runs forever. Every **30 seconds** it checks whether a `main.ps1` process exists *and* whether the configured port (`$env:PORT`, default `5000`) is actually accepting connections. If either check fails, it relaunches `main.ps1`. Writes every watchdog event to SQL Server `WatchdogLogs` when database logging is enabled, and always keeps `Pro\logs\watchdog_yyyyMMdd.log` as a local fallback/diagnostic log with the same 15-day retention. |
| `Install-AutoStart.ps1` | **Run once, as Administrator.** Registers a Scheduled Task named `InspecPortal-Watchdog` that launches `Watchdog.ps1` **at every system boot**, running as `SYSTEM` so it starts before anyone logs in. It also kicks the task off immediately, so the app comes up right away instead of waiting for a reboot. |
| `Uninstall-AutoStart.ps1` | **Run as Administrator.** Removes the `InspecPortal-Watchdog` scheduled task and force-stops any running `Watchdog.ps1` / `main.ps1` processes. |

### The whole picture

```
System boot
  └─ Task Scheduler: "InspecPortal-Watchdog" (trigger: At startup, runs as SYSTEM)
       └─ Watchdog.ps1                              (runs forever)
            ├─ every 30s: is main.ps1 alive + is the port open?
            ├─ not running?  → starts main.ps1 automatically
            └─ logs every check/action → SQL Server WatchdogLogs
                                         └─ local fallback → logs\watchdog_*.log
                   main.ps1 logs its own activity     → logs\app_*.log
```

### Installing it

```powershell
cd Pro
powershell.exe -ExecutionPolicy Bypass -File .\Install-AutoStart.ps1
```

### Checking it worked

```powershell
Get-ScheduledTask -TaskName "InspecPortal-Watchdog" | Get-ScheduledTaskInfo

Get-Content "Pro\logs\app_$(Get-Date -Format yyyyMMdd).log" -Tail 50 -Wait
Get-Content "Pro\logs\watchdog_$(Get-Date -Format yyyyMMdd).log" -Tail 50 -Wait
```

### Testing the auto-restart

Kill the `powershell.exe` process running `main.ps1`. Within 30 seconds the watchdog log should show `Health check FAILED ... Restarting...`, and the app should come back up on its own.

### Testing auto-start after a reboot

Restart the server. The scheduled task fires on its own — no login needed, since it runs as `SYSTEM` — the watchdog starts, notices the app isn't up yet, and launches it.

### Removing it

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\Uninstall-AutoStart.ps1
```

---

## 7. Configuration

`main.ps1` reads these environment variables at startup (defaults shown):

| Variable | Default | Purpose |
|---|---|---|
| `Testserver_COMPUTER_NAME` | `Testserver` | Default target server name |
| `Testserver_USERNAME` | *(empty)* | Optional default remote username (the form can override it) |
| `Testserver_PASSWORD` | *(empty)* | Optional default remote password (the form can override it) — **secret** |
| `AUTOMATE_TOKEN` | *(none — required)* | InSpec Automate API token used by `inspec automate login` — **secret**. Scans fail with a clear error if it is not set. |
| `AUTOMATE_URL` | `https://automate.optum.com` | Automate server URL |
| `AUTOMATE_USER` | `optumcompliance` | Automate user name |
| `AUTOMATE_PROFILE` | `compliance://optumcompliance/optum_windows_standard_profile` | Compliance profile to execute |
| `Testserver_REPORT_PATH` | `C:\inspec\reports` | Report folder on the target server |
| `PORT` | `5000` | Port the HTTP listener binds to (also read by `Watchdog.ps1`) |
| `MAX_CONCURRENT_REQUESTS` | `10` | Size of the request-handler runspace pool — how many HTTP requests can be served in parallel. Values below 10 are floored to 10. |

These are just the startup defaults — the front-end form lets whoever's using it override server name, username, and password on a per-run basis, sent through `POST /api/config`.

### Setting the secrets (no secrets in code)

Run once, **as the account that runs the portal**:

```powershell
.\Programs\Set-PortalEnvironment.ps1            # User scope (recommended)
```

This prompts (hidden input) and saves persistent environment variables. Then **restart the scheduled task / watchdog** — environment variables are only read when a process starts. Use `-Scope Machine` only if the portal runs as SYSTEM (machine-scope variables are readable by every local user).

Notes:
- `Watchdog.ps1` launches `main.ps1` as a child process, so it inherits the variables automatically.
- Never put these values in `database.json`, source files, or logs. The app only logs whether each value is *set*, never the value.
- Rotate the Automate token if it was ever stored in source control or shared in a zip (an earlier version had it hard-coded).
- For automated deployment from GitHub Actions on a self-hosted runner, set them with `[Environment]::SetEnvironmentVariable('AUTOMATE_TOKEN', $env:AUTOMATE_TOKEN, 'User')` in a step that receives `${{ secrets.AUTOMATE_TOKEN }}` via `env:`.

> **Note:** credentials submitted through the form only live in memory, scoped to that browser's session (a thread-safe dictionary keyed by a `sid` cookie — see §2a). The app itself doesn't write them to disk.

---

## 8. SQL Server logging

Both application and watchdog logs are persisted to SQL Server when database logging is enabled. Database details are externalized to `Config\database.json`; no DB IP address, username, or password is hard-coded in the PowerShell source.

### Database files

| File | Purpose |
|---|---|
| `Config\database.json` | External SQL Server connection configuration |
| `Config\README.md` | Database configuration and security guidance |
| `Programs\Database.ps1` | SQL Server provider/connection and parameterized insert logic |
| `Programs\Logging.ps1` | Application logging and database/local fallback handling |
| `Programs\Test-DatabaseConnection.ps1` | Safe connectivity test |
| `Database\001_create_watchdog_logs.sql` | Creates `WatchdogLogs` |
| `Database\002_create_application_logs.sql` | Creates `ApplicationLogs` |
| `Database\003_create_log_app_user.sql` | Optional least-privilege logger account template |

### WatchdogLogs columns

- `WatchdogLogId`
- `LogTimestamp`
- `LogLevel`
- `ServiceName`
- `ServiceStatus`
- `RestartAttempted`
- `RestartResult`
- `PortNumber`
- `Message`

No `MachineName`, `ProcessId`, or `CreatedAtUtc` columns are included.

### ApplicationLogs columns

- `ApplicationLogId`
- `LogTimestamp`
- `LogLevel`
- `ProcessId`
- `ThreadId`
- `RequestMethod`
- `Endpoint`
- `JobId`
- `ServerName`
- `SessionId`
- `ReportFileName`
- `ReportPath`
- `ContentLength`
- `SuccessFlag`
- `ErrorMessage`
- `Message`

### Logging behavior

1. The application/watchdog writes its local fallback log so diagnostics are still available during a database outage.
2. When SQL Server is available, the structured event is inserted into the appropriate table using parameterized SQL.
3. Database credentials are loaded from `Config\database.json`.
4. Database errors do not terminate the application/watchdog.
5. Database logging retries periodically.

### Initial setup

1. Install **SQL Server Connector/NET** on the application/watchdog machine.
2. Run `Database\001_create_watchdog_logs.sql`.
3. Run `Database\002_create_application_logs.sql`.
4. Optionally create a dedicated account using `Database\003_create_log_app_user.sql`.
5. Edit `Config\database.json` with the SQL Server server IP/hostname, port, database, username, password, and provider DLL path if required.
6. Verify TCP connectivity to the SQL Server server.
7. Run `powershell.exe -ExecutionPolicy Bypass -File .\Programs\Test-DatabaseConnection.ps1`.
8. Start/restart the application/watchdog.

### Example queries

```sql
SELECT
    WatchdogLogId,
    LogTimestamp,
    LogLevel,
    ServiceName,
    ServiceStatus,
    RestartAttempted,
    RestartResult,
    PortNumber,
    Message
FROM WatchdogLogs
ORDER BY WatchdogLogId DESC
LIMIT 1000;
```


```sql
SELECT
    ApplicationLogId,
    LogTimestamp,
    LogLevel,
    ProcessId,
    ThreadId,
    RequestMethod,
    Endpoint,
    JobId,
    ServerName,
    SessionId,
    ReportFileName,
    ReportPath,
    ContentLength,
    SuccessFlag,
    ErrorMessage,
    Message
FROM ApplicationLogs
ORDER BY ApplicationLogId DESC
LIMIT 1000;
```

`Config\database.json` contains placeholders in the distributed project. Replace them with real values on the target server and protect the file with NTFS permissions.


## 9. Running it

```powershell
cd Pro
powershell.exe -ExecutionPolicy Bypass -File .\main.ps1
```

Then head to `http://localhost:5000/` directly, or to an IIS site with `C_inetpub_HtmlReportsViewer\web.config` applied (reverse-proxying to port 5000).

For production, it's worth setting up the watchdog/auto-start (§6) so the app survives crashes and reboots without anyone having to babysit it.

---

## 10. A few things worth knowing

- Credentials and the Automate token are no longer hard-coded: they come from environment variables (see §7). Use `Set-PortalEnvironment.ps1` to set them, and move to a secrets manager later if your organisation requires it.
- `Test-ValidReportFilename` limits report filenames to a bare `*.html` name with no path separators — that's what keeps `/api/report/{filename}` and `/api/download/{filename}` safe from path traversal.

## Database logging

This version uses Microsoft SQL Server through `System.Data.SqlClient`. No MySQL Connector/NET DLL is required.

Configure the connection in `..\Config\database.json` and test it with:

`powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test-DatabaseConnection.ps1`
