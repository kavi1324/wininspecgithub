/*
  OPTIONAL - keeps the log tables small.
  Deletes rows older than @RetentionDays from dbo.ApplicationLogs and dbo.WatchdogLogs.
  Run it manually, or schedule it (SQL Server Agent job / Task Scheduler + sqlcmd).
*/
USE [windows_inspec_portal_db];
GO

DECLARE @RetentionDays INT = 30;
DECLARE @Cutoff DATETIME2 = DATEADD(DAY, -@RetentionDays, SYSUTCDATETIME());

DELETE FROM dbo.ApplicationLogs WHERE LogTimestamp < @Cutoff;
PRINT CONCAT('ApplicationLogs rows deleted: ', @@ROWCOUNT);

DELETE FROM dbo.WatchdogLogs WHERE LogTimestamp < @Cutoff;
PRINT CONCAT('WatchdogLogs rows deleted: ', @@ROWCOUNT);
GO
