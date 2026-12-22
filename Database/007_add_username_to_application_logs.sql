/*
  InSpec Portal - add the UserName column to dbo.ApplicationLogs.
  Run once in SSMS as a login that may ALTER the table (ask your DBA).
  Then restart the portal service so it notices the new column.

  UserName = the user name typed in "Connection Details" (the password is never logged).
  It powers: Unique users tile, "Users and report clicks", "Unique users per day".
*/
USE [windows_inspec_portal_db];
GO

IF COL_LENGTH(N'dbo.ApplicationLogs', N'UserName') IS NULL
    ALTER TABLE dbo.ApplicationLogs ADD UserName NVARCHAR(256) NULL;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_UserName' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_UserName ON dbo.ApplicationLogs(UserName);
GO
