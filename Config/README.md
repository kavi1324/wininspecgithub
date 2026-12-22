# External SQL Server database configuration

Edit `database.json` before enabling database logging.

## SQL Server settings

- `Enabled`: `true` enables database logging; `false` keeps local file logging only.
- `Server`: SQL Server hostname/IP, e.g. `SQLSERVER01` or `10.10.20.15`.
- `Port`: normally `1433`. Use `0` when `Server` already contains a named instance such as `SQLSERVER01\\SQLEXPRESS`.
- `DatabaseName`: normally `windows_inspec_portal_db`.
- `Username` / `Password`: SQL Server login when `IntegratedSecurity` is `false`.
- `IntegratedSecurity`: `true` to use the Windows account running the application; `false` to use SQL authentication.
- `Encrypt`: whether the SQL connection should use TLS encryption.
- `TrustServerCertificate`: when `Encrypt` is true, controls whether the server certificate is trusted without normal certificate-chain validation.
- `ConnectionTimeout`: SQL connection timeout in seconds.
- `CommandTimeout`: SQL command timeout in seconds.
- `DatabaseRetrySeconds`: how long to wait before retrying after a database failure.
- `PortalServiceName` (default `InSpecPortal`) / `PortalPort` (default `5000`): values stored in the ServiceName and PortNumber columns of `dbo.WatchdogLogs` for application logs.
- `DatabaseConsoleDebug` (default `true`): print each INSERT payload to the console before it is sent to SQL Server.
- `DatabaseConsoleMaxChars` (default `4000`): console-only truncation length; the full row is still inserted.

No MySQL connector or DLL is required. The application uses `System.Data.SqlClient`.

## Example: SQL authentication

```json
{
  "Enabled": true,
  "Server": "10.20.30.40",
  "Port": 1433,
  "DatabaseName": "windows_inspec_portal_db",
  "Username": "inspec_portal_logger",
  "Password": "PUT_YOUR_PASSWORD_HERE",
  "IntegratedSecurity": false,
  "Encrypt": false,
  "TrustServerCertificate": true,
  "ConnectionTimeout": 10,
  "CommandTimeout": 10,
  "DatabaseRetrySeconds": 60
}
```

## Example: Windows Integrated Security

```json
{
  "Enabled": true,
  "Server": "SQLSERVER01",
  "Port": 1433,
  "DatabaseName": "windows_inspec_portal_db",
  "Username": "",
  "Password": "",
  "IntegratedSecurity": true,
  "Encrypt": false,
  "TrustServerCertificate": true,
  "ConnectionTimeout": 10,
  "CommandTimeout": 10,
  "DatabaseRetrySeconds": 60
}
```

When IntegratedSecurity is true, the SQL Server login must exist for the Windows account that runs the portal/watchdog.

## Named instance example

```json
"Server": "SQLSERVER01\\SQLEXPRESS",
"Port": 0
```

The PowerShell application passes the named instance through without appending `,1433`.


## Environment-specific connection used in DB Debug v5

The supplied `database.json` is preconfigured for Windows Integrated Authentication and the host `wp000206768cls.ms.ds.uhc.com` on TCP port 1433. Confirm this hostname and port are approved/reachable in your environment. The app uses the Windows account that launches it; that account must have SQL Server login and INSERT permissions. `TrustServerCertificate` bypasses certificate-chain validation; use only if approved by your organization.

- `DatabaseLogMode` (`Summary` default / `Verbose`), `DatabaseSkipEndpoints`, `DatabaseMaxMessageChars`, `WatchdogHeartbeatMinutes`: control how many rows are written to SQL Server. See `DATABASE_LOGGING_SETUP.md`.
