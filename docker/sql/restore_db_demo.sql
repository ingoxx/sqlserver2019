USE [master];
-- GO
RESTORE DATABASE [SQLTestDB_111] 
FROM DISK = '/var/opt/mssql/data/SQLTestDB_222' WITH  FILE = 1, NOUNLOAD, STATS = 5;
-- GO

