SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#Log') IS NOT NULL DROP TABLE #Log;
CREATE TABLE #Log (
    DBName   SYSNAME,
    UserName SYSNAME,
    Status   NVARCHAR(50),
    Detail   NVARCHAR(MAX)
);

-- 1. 配置要创建的用户名及初始密码（若实例登录名已存在，不会修改原密码）
DECLARE @Users TABLE (
    UserName        SYSNAME,
    DefaultPassword NVARCHAR(128)
);
INSERT INTO @Users (UserName, DefaultPassword)
VALUES
    (N'web',  N'ASDJI9234JID0JDAjdu913'),   -- 请修改为你的强密码
    (N'game', N'gASDJI9234JID0JDAjdu913');  -- 请修改为你的强密码

DECLARE @UserName SYSNAME, @DefaultPwd NVARCHAR(128), @DBName SYSNAME, @SQL NVARCHAR(MAX);

-- ============================================================
-- 第一步：检查并创建实例级登录名 (Login)
-- ============================================================
DECLARE login_cur CURSOR LOCAL FAST_FORWARD FOR
SELECT UserName, DefaultPassword FROM @Users;

OPEN login_cur;
FETCH NEXT FROM login_cur INTO @UserName, @DefaultPwd;

WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        IF SUSER_ID(@UserName) IS NULL
        BEGIN
            -- 如测试环境需要使用简单密码，可将 CHECK_POLICY = ON 改为 OFF
            SET @SQL = N'CREATE LOGIN ' + QUOTENAME(@UserName)
                     + N' WITH PASSWORD = N' + CHAR(39) + REPLACE(@DefaultPwd, CHAR(39), CHAR(39) + CHAR(39)) + CHAR(39)
                     + N', DEFAULT_DATABASE = [master], CHECK_EXPIRATION = OFF, CHECK_POLICY = ON;';
            EXEC sp_executesql @SQL;

            INSERT INTO #Log (DBName, UserName, Status, Detail)
            VALUES (N'[实例登录名]', @UserName, N'成功', N'新建登录名完成');
        END
        ELSE
        BEGIN
            INSERT INTO #Log (DBName, UserName, Status, Detail)
            VALUES (N'[实例登录名]', @UserName, N'跳过', N'登录名已存在，沿用原密码');
        END
    END TRY
    BEGIN CATCH
        INSERT INTO #Log (DBName, UserName, Status, Detail)
        VALUES (N'[实例登录名]', @UserName, N'失败', ERROR_MESSAGE());
    END CATCH

    FETCH NEXT FROM login_cur INTO @UserName, @DefaultPwd;
END

CLOSE login_cur;
DEALLOCATE login_cur;

-- ============================================================
-- 第二步：在各个数据库中创建用户 (User) 并授予角色权限
-- ============================================================
DECLARE db_cur CURSOR LOCAL FAST_FORWARD FOR
SELECT d.name, u.UserName
FROM sys.databases d
CROSS JOIN @Users u
WHERE d.database_id > 4          -- 排除系统库 (master, tempdb, model, msdb)
  AND d.state_desc = N'ONLINE'
  AND d.is_read_only = 0
  -- 如果只想授权指定的几个库，取消下面这行的注释并修改库名：
  -- AND d.name IN (N'a', N'b', N'c', N'd')
ORDER BY d.name, u.UserName;

OPEN db_cur;
FETCH NEXT FROM db_cur INTO @DBName, @UserName;

WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        SET @SQL = N'
        USE ' + QUOTENAME(@DBName) + N';

        DECLARE @Action NVARCHAR(100) = N'''';

        IF DATABASE_PRINCIPAL_ID(@User) IS NULL
        BEGIN
            DECLARE @CreateSql NVARCHAR(500) = N''CREATE USER '' + QUOTENAME(@User) + N'' FOR LOGIN '' + QUOTENAME(@User) + N'' WITH DEFAULT_SCHEMA = [dbo];'';
            EXEC sp_executesql @CreateSql;
            SET @Action = N''新建用户并授权'';
        END
        ELSE
        BEGIN
            -- 若用户已存在，顺便修正其与同名登录名的映射（防止孤立用户）
            IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = @User AND type = ''S'')
            BEGIN
                DECLARE @FixSql NVARCHAR(500) = N''ALTER USER '' + QUOTENAME(@User) + N'' WITH LOGIN = '' + QUOTENAME(@User) + N'';'';
                EXEC sp_executesql @FixSql;
            END
            SET @Action = N''用户已存在，补充授权'';
        END

        -- 授予 db_datareader, db_datawriter, db_owner 权限
        DECLARE @GrantSql NVARCHAR(1000) =
            N''ALTER ROLE [db_datareader] ADD MEMBER '' + QUOTENAME(@User) + N''; '' +
            N''ALTER ROLE [db_datawriter] ADD MEMBER '' + QUOTENAME(@User) + N''; '' +
            N''ALTER ROLE [db_owner] ADD MEMBER '' + QUOTENAME(@User) + N'';'';
        EXEC sp_executesql @GrantSql;

        INSERT INTO #Log (DBName, UserName, Status, Detail)
        VALUES (@DB, @User, N''成功'', @Action + N'' (db_datareader, db_datawriter, db_owner)'');
        ';

        EXEC sp_executesql
            @SQL,
            N'@User SYSNAME, @DB SYSNAME',
            @User = @UserName,
            @DB = @DBName;
    END TRY
    BEGIN CATCH
        INSERT INTO #Log (DBName, UserName, Status, Detail)
        VALUES (@DBName, @UserName, N'失败', ERROR_MESSAGE());
    END CATCH

    FETCH NEXT FROM db_cur INTO @DBName, @UserName;
END

CLOSE db_cur;
DEALLOCATE db_cur;

-- 输出结果表
SELECT DBName AS [数据库], UserName AS [用户名], Status AS [状态], Detail AS [详细信息]
FROM #Log
ORDER BY CASE WHEN DBName = N'[实例登录名]' THEN 0 ELSE 1 END, DBName, UserName;