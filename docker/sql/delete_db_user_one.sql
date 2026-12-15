SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#Log') IS NOT NULL DROP TABLE #Log;
CREATE TABLE #Log (
    DBName   SYSNAME,
    UserName SYSNAME,
    Status   NVARCHAR(50),
    Detail   NVARCHAR(MAX)
);

-- 配置需要删除的用户名
DECLARE @Users TABLE (UserName SYSNAME);
INSERT INTO @Users (UserName) VALUES (N'web'), (N'game');

DECLARE @DBName SYSNAME, @UserName SYSNAME, @SQL NVARCHAR(MAX);

DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
SELECT d.name, u.UserName
FROM sys.databases d
CROSS JOIN @Users u
WHERE d.database_id > 4          -- 排除系统库；如果 master/model/msdb 里也有，把这行改成 d.name <> N'tempdb'
  AND d.state_desc = N'ONLINE'
  AND d.is_read_only = 0
  -- 如果只想清理指定的几个库，取消下面这行的注释：
  -- AND d.name IN (N'a', N'b', N'c', N'd')
ORDER BY d.name, u.UserName;

OPEN cur;
FETCH NEXT FROM cur INTO @DBName, @UserName;

WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        SET @SQL = N'
        USE ' + QUOTENAME(@DBName) + N';

        DECLARE @ActualName SYSNAME, @Pid INT;
        SELECT TOP (1)
            @ActualName = name,
            @Pid = principal_id
        FROM sys.database_principals
        WHERE LOWER(name) = LOWER(@User)
          AND type NOT IN (''R'', ''A'') -- 排除角色，覆盖所有类型的用户
          AND name NOT IN (''dbo'', ''guest'', ''INFORMATION_SCHEMA'', ''sys'');

        IF @Pid IS NULL
        BEGIN
            INSERT INTO #Log (DBName, UserName, Status, Detail)
            VALUES (@DB, @User, N''跳过'', N''该库中不存在此用户'');
        END
        ELSE
        BEGIN
            DECLARE @FixAuth NVARCHAR(MAX) = N'''';

            -- 1. 转移架构 (Schema) 所有权给 dbo
            SELECT @FixAuth = @FixAuth + N''ALTER AUTHORIZATION ON SCHEMA::'' + QUOTENAME(name) + N'' TO [dbo]; ''
            FROM sys.schemas
            WHERE principal_id = @Pid;

            -- 2. 转移自定义角色 (Role) 所有权给 dbo
            SELECT @FixAuth = @FixAuth + N''ALTER AUTHORIZATION ON ROLE::'' + QUOTENAME(name) + N'' TO [dbo]; ''
            FROM sys.database_principals
            WHERE type = ''R'' AND owning_principal_id = @Pid;

            -- 3. 转移直接属于该用户的对象 (Object) 给所属架构
            SELECT @FixAuth = @FixAuth + N''ALTER AUTHORIZATION ON OBJECT::'' + QUOTENAME(SCHEMA_NAME(schema_id)) + N''.'' + QUOTENAME(name) + N'' TO SCHEMA OWNER; ''
            FROM sys.objects
            WHERE principal_id = @Pid AND parent_object_id = 0;

            -- 4. 转移自定义类型 (Type) 给所属架构
            SELECT @FixAuth = @FixAuth + N''ALTER AUTHORIZATION ON TYPE::'' + QUOTENAME(SCHEMA_NAME(schema_id)) + N''.'' + QUOTENAME(name) + N'' TO SCHEMA OWNER; ''
            FROM sys.types
            WHERE principal_id = @Pid;

            IF @FixAuth <> N''''
                EXEC sp_executesql @FixAuth;

            DECLARE @DropCmd NVARCHAR(500) = N''DROP USER '' + QUOTENAME(@ActualName) + N'';'';
            EXEC sp_executesql @DropCmd;

            INSERT INTO #Log (DBName, UserName, Status, Detail)
            VALUES (@DB, @ActualName, N''删除成功'',
                CASE WHEN @FixAuth <> N'''' THEN N''已自动转移关联权限: '' + @FixAuth ELSE N''直接删除'' END);
        END';

        EXEC sp_executesql
            @SQL,
            N'@User SYSNAME, @DB SYSNAME',
            @User = @UserName,
            @DB = @DBName;
    END TRY
    BEGIN CATCH
        INSERT INTO #Log (DBName, UserName, Status, Detail)
        VALUES (@DBName, @UserName, N'删除失败', ERROR_MESSAGE());
    END CATCH

    FETCH NEXT FROM cur INTO @DBName, @UserName;
END

CLOSE cur;
DEALLOCATE cur;

-- 输出结果表
SELECT DBName AS [数据库], UserName AS [用户名], Status AS [状态], Detail AS [详细信息]
FROM #Log
ORDER BY DBName, UserName;