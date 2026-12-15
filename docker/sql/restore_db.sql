USE [master];
GO
RESTORE DATABASE [MGMatch] 
FROM DISK = '/var/opt/mssql/data/MGMatch.bak' WITH  FILE = 1, NOUNLOAD, STATS = 5;
GO

