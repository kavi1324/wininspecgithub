/*
  InSpec Portal - SQL Server Watchdog Logs
  Run in SQL Server Management Studio (SSMS).
*/

IF DB_ID(N'windows_inspec_portal_db') IS NULL
BEGIN
    CREATE DATABASE [windows_inspec_portal_db];
END
GO

USE [windows_inspec_portal_db];
GO

IF OBJECT_ID(N'dbo.WatchdogLogs', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.WatchdogLogs
    (
        WatchdogLogId BIGINT IDENTITY(1,1) NOT NULL,
        LogTimestamp DATETIME2(3) NOT NULL,
        LogLevel NVARCHAR(10) NOT NULL,
        ServiceName NVARCHAR(100) NOT NULL,
        ServiceStatus NVARCHAR(30) NOT NULL,
        RestartAttempted BIT NOT NULL CONSTRAINT DF_WatchdogLogs_RestartAttempted DEFAULT (0),
        RestartResult NVARCHAR(50) NOT NULL,
        PortNumber INT NOT NULL,
        Message NVARCHAR(MAX) NOT NULL,
        CONSTRAINT PK_WatchdogLogs PRIMARY KEY CLUSTERED (WatchdogLogId)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WatchdogLogs_LogTimestamp' AND object_id = OBJECT_ID(N'dbo.WatchdogLogs'))
    CREATE INDEX IX_WatchdogLogs_LogTimestamp ON dbo.WatchdogLogs(LogTimestamp);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WatchdogLogs_LogLevel' AND object_id = OBJECT_ID(N'dbo.WatchdogLogs'))
    CREATE INDEX IX_WatchdogLogs_LogLevel ON dbo.WatchdogLogs(LogLevel);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WatchdogLogs_ServiceStatus' AND object_id = OBJECT_ID(N'dbo.WatchdogLogs'))
    CREATE INDEX IX_WatchdogLogs_ServiceStatus ON dbo.WatchdogLogs(ServiceStatus);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WatchdogLogs_ServiceName_LogTimestamp' AND object_id = OBJECT_ID(N'dbo.WatchdogLogs'))
    CREATE INDEX IX_WatchdogLogs_ServiceName_LogTimestamp ON dbo.WatchdogLogs(ServiceName, LogTimestamp);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WatchdogLogs_RestartAttempted' AND object_id = OBJECT_ID(N'dbo.WatchdogLogs'))
    CREATE INDEX IX_WatchdogLogs_RestartAttempted ON dbo.WatchdogLogs(RestartAttempted);
GO
