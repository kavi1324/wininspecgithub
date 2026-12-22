/*
  Optional least-privilege SQL Server login/user for the portal logger.
  Run as a SQL Server administrator.
  Replace the placeholders before executing.
*/

USE [master];
GO

IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'inspec_portal_logger')
BEGIN
    CREATE LOGIN [inspec_portal_logger]
    WITH PASSWORD = N'REPLACE_WITH_A_STRONG_PASSWORD';
END
GO

USE [windows_inspec_portal_db];
GO

IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'inspec_portal_logger')
BEGIN
    CREATE USER [inspec_portal_logger] FOR LOGIN [inspec_portal_logger];
END
GO

GRANT INSERT, SELECT ON dbo.WatchdogLogs TO [inspec_portal_logger];
GRANT INSERT, SELECT ON dbo.ApplicationLogs TO [inspec_portal_logger];
GO
