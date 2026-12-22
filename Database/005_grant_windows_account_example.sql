/*
  OPTIONAL - only for IntegratedSecurity=true (Windows authentication) when the
  Task Scheduler task runs as SYSTEM.

  As SYSTEM, SQL Server sees the COMPUTER account: <DOMAIN>\<COMPUTERNAME>$
  Replace the placeholder below (example: [MS\WN000214496$]) and run this in
  SSMS as a login that is allowed to create logins/users (ask your DBA).
  Alternative: run the task as a real user instead -
    powershell.exe -ExecutionPolicy Bypass -File .\Install-AutoStart.ps1 -RunAsUser
*/
USE [master];
GO
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'MS\WN000214496$')
    CREATE LOGIN [MS\WN000214496$] FROM WINDOWS;
GO

USE [windows_inspec_portal_db];
GO
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'MS\WN000214496$')
    CREATE USER [MS\WN000214496$] FOR LOGIN [MS\WN000214496$];
GO
GRANT INSERT, SELECT ON dbo.ApplicationLogs TO [MS\WN000214496$];
GRANT INSERT, SELECT ON dbo.WatchdogLogs    TO [MS\WN000214496$];
GO
