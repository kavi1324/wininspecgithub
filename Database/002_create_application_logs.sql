/*
  InSpec Portal - SQL Server Application Logs
  Run in SQL Server Management Studio (SSMS).
*/

IF DB_ID(N'windows_inspec_portal_db') IS NULL
BEGIN
    CREATE DATABASE [windows_inspec_portal_db];
END
GO

USE [windows_inspec_portal_db];
GO

IF OBJECT_ID(N'dbo.ApplicationLogs', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ApplicationLogs
    (
        ApplicationLogId BIGINT IDENTITY(1,1) NOT NULL,
        LogTimestamp DATETIME2(3) NOT NULL,
        LogLevel NVARCHAR(10) NOT NULL,
        ProcessId INT NOT NULL,
        ThreadId INT NOT NULL,
        RequestMethod NVARCHAR(20) NULL,
        Endpoint NVARCHAR(500) NULL,
        JobId NVARCHAR(100) NULL,
        ServerName NVARCHAR(255) NULL,
        SessionId NVARCHAR(100) NULL,
        UserName NVARCHAR(256) NULL,
        ReportFileName NVARCHAR(500) NULL,
        ReportPath NVARCHAR(1000) NULL,
        ContentLength BIGINT NOT NULL CONSTRAINT DF_ApplicationLogs_ContentLength DEFAULT (0),
        SuccessFlag BIT NULL,
        ErrorMessage NVARCHAR(MAX) NULL,
        Message NVARCHAR(MAX) NOT NULL,
        CONSTRAINT PK_ApplicationLogs PRIMARY KEY CLUSTERED (ApplicationLogId)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_LogTimestamp' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_LogTimestamp ON dbo.ApplicationLogs(LogTimestamp);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_LogLevel' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_LogLevel ON dbo.ApplicationLogs(LogLevel);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_Endpoint' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_Endpoint ON dbo.ApplicationLogs(Endpoint);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_JobId' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_JobId ON dbo.ApplicationLogs(JobId);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_ServerName' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_ServerName ON dbo.ApplicationLogs(ServerName);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_SessionId' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_SessionId ON dbo.ApplicationLogs(SessionId);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ApplicationLogs_SuccessFlag' AND object_id = OBJECT_ID(N'dbo.ApplicationLogs'))
    CREATE INDEX IX_ApplicationLogs_SuccessFlag ON dbo.ApplicationLogs(SuccessFlag);
GO
