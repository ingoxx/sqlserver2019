#!/bin/bash

# 引入外部全局变量配置文件 val.sh
if [ ! -f "./val.sh" ]; then
    log_err "未找到配置文件 ./val.sh，请确认文件是否存在！"
    exit 1
fi
source ./val.sh

# ========================================================
# SQL Server 自动化运维脚本 (支持智能分发还原 & 按需/暴力一键清理)
# ========================================================

# 1. 数据库节点与连接配置
# CONTAINER_NAME="mssql-1"         # 运行 sqlcmd 工具所在的本地容器名称
# PRIMARY_NODE="mssql-1,1433"      # 主节点 IP
# SECONDARY_NODE="mssql-2,1433"    # 从节点 IP

# SA_USER="sa"
# SA_PASS="MyC0am9l&xP@sFsw0rd"

# 2. 基础路径配置 (全部为【容器内部】的路径)
# BAK_BASE_DIR="/db"
# DEFAULT_DATA_PATH="/var/opt/mssql/data"
# DEFAULT_LOG_PATH="/var/opt/mssql/data"

# 3. 任务列表配置 (数据库名|备份文件名|自定义数据目录|自定义日志目录)
# DATABASES=(
#     "MGCenter|MGCenter.bak||"
#     "MGGame|MGGame.bak||"
#     "MGMatch|MGMatch.bak||"
#     "MGStock|MGStock.bak||"
#     "MGUsers|MGUsers.bak||"
#     "MGActivity|MGActivity.bak|/log|/log"
#     "MGLog|MGLog.bak|/log|/log"
# )

# 用于存放用户选择的数据库列表
SELECTED_DATABASES=()

# ===================== 核心功能 0：公共的选择交互 =======================
function select_databases() {
    local ACTION_NAME=$1
    echo "=========================================================="
    echo "请选择需要【${ACTION_NAME}】的数据库 (输入序号，多个用逗号分隔):"
    echo "  [0] ALL (全部${ACTION_NAME})"
    local i=1
    for entry in "${DATABASES[@]}"; do
        entry=$(echo "$entry" | tr -d '\r')
        IFS="|" read -r DB_NAME _ _ _ <<< "$entry"
        echo "  [$i] $DB_NAME"
        ((i++))
    done
    echo "=========================================================="
    read -p "👉 请输入选项 (例如: 1,3,5，或输入 0/all): " USER_CHOICES

    SELECTED_DATABASES=()
    
    # 将输入的逗号替换为空格，以便 bash 方便地进行循环拆分遍历
    local CHOICES_NORMALIZED=$(echo "$USER_CHOICES" | tr ',' ' ')
    local CHOICES_LOWER=$(echo "$CHOICES_NORMALIZED" | tr '[:upper:]' '[:lower:]')
    
    # 判断是否选择全部
    if [[ " $CHOICES_LOWER " =~ " 0 " ]] || [[ " $CHOICES_LOWER " =~ " all " ]]; then
        SELECTED_DATABASES=("${DATABASES[@]}")
        echo "💡 已选择：${ACTION_NAME}全部数据库 (ALL)"
    else
        for choice in $CHOICES_NORMALIZED; do
            if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#DATABASES[@]}" ]; then
                SELECTED_DATABASES+=("${DATABASES[$((choice-1))]}")
            fi
        done
    fi
}

# ===================== 核心功能 1.1：解除 AG 组绑定 =======================
function remove_dbs_from_ag() {
    local NODE_IP=$1
    echo "----------------------------------------------------------"
    echo "✂️  正在主节点 [$NODE_IP] 上检查并解除可用性组 (AG) 绑定..."

    for entry in "${SELECTED_DATABASES[@]}"; do
        entry=$(echo "$entry" | tr -d '\r')
        IFS="|" read -r DB_NAME _ _ _ <<< "$entry"
        
        REMOVE_AG_SQL=$(cat <<EOF
SET NOCOUNT ON;
USE [master];
GO

DECLARE @TargetDB NVARCHAR(128) = N'${DB_NAME}';
DECLARE @ActualDB NVARCHAR(128);
DECLARE @agName NVARCHAR(128);

-- 获取数据库真实名称
SELECT TOP 1 @ActualDB = name FROM sys.databases WHERE name = @TargetDB OR name LIKE @TargetDB + '%' COLLATE Latin1_General_BIN;

IF @ActualDB IS NOT NULL AND ISNULL(SERVERPROPERTY('IsHadrEnabled'), 0) = 1
BEGIN
    -- 查找该数据库所在的 AG 组名称
    SELECT @agName = ag.name FROM sys.availability_databases_cluster adc 
    JOIN sys.availability_groups ag ON adc.group_id = ag.group_id 
    WHERE adc.database_name = @ActualDB;

    IF @agName IS NOT NULL
    BEGIN
        PRINT '-> Database [' + @ActualDB + '] is in AG [' + @agName + ']. Removing it now...';
        BEGIN TRY
            EXEC(N'ALTER AVAILABILITY GROUP [' + @agName + N'] REMOVE DATABASE [' + @ActualDB + N'];');
            PRINT '-> [SUCCESS] Removed from AG.';
        END TRY
        BEGIN CATCH
            PRINT '-> [WARNING] Failed to remove from AG: ' + ERROR_MESSAGE();
        END CATCH
    END
    ELSE
    BEGIN
        PRINT '-> Database [' + @ActualDB + '] is NOT in any AG. Skipping AG removal.';
    END
END
GO
EOF
        )
        docker exec -i "$CONTAINER_NAME" /opt/mssql-tools/bin/sqlcmd -S "$NODE_IP" -U "$SA_USER" -P "$SA_PASS" -C -y 0 <<< "$REMOVE_AG_SQL"
    done
}

# ===================== 核心功能 1.2：【核弹级】一键删除 =======================
function drop_databases() {
    local NODE_IP=$1
    local NODE_NAME=$2

    echo "----------------------------------------------------------"
    echo "🗑️  正在清理 [$NODE_NAME : $NODE_IP] 上的物理数据库..."
    
    for entry in "${SELECTED_DATABASES[@]}"; do
        entry=$(echo "$entry" | tr -d '\r')
        IFS="|" read -r DB_NAME BAK_FILE CUSTOM_DATA CUSTOM_LOG <<< "$entry"
        
        DROP_SQL=$(cat <<EOF
SET NOCOUNT ON;
USE [master];
GO

DECLARE @TargetDB NVARCHAR(128) = N'${DB_NAME}';
DECLARE @ActualDB NVARCHAR(128);
DECLARE @DbState NVARCHAR(60);

SELECT TOP 1 @ActualDB = name, @DbState = state_desc 
FROM sys.databases 
WHERE name = @TargetDB OR name LIKE @TargetDB + '%' COLLATE Latin1_General_BIN;

IF @ActualDB IS NOT NULL
BEGIN
    PRINT '-> Processing DB: ' + @ActualDB + ' (State: ' + ISNULL(@DbState, 'UNKNOWN') + ')';

    -- 针对从节点防御性措施：强制脱离由于网络延迟遗留的 HADR 状态
    IF ISNULL(SERVERPROPERTY('IsHadrEnabled'), 0) = 1
    BEGIN
        BEGIN TRY EXEC(N'ALTER DATABASE [' + @ActualDB + N'] SET HADR OFF;'); END TRY BEGIN CATCH END CATCH;
    END

    -- 针对传统镜像的防御解除
    BEGIN TRY EXEC(N'ALTER DATABASE [' + @ActualDB + N'] SET PARTNER OFF;'); END TRY BEGIN CATCH END CATCH;
    BEGIN TRY EXEC sp_removedbreplication @ActualDB; END TRY BEGIN CATCH END CATCH;

    -- 精准狙击，KILL 掉所有会话
    DECLARE @KillSQL NVARCHAR(MAX) = N'';
    SELECT @KillSQL = @KillSQL + N'KILL ' + CAST(session_id AS NVARCHAR(10)) + N'; '
    FROM sys.dm_exec_sessions 
    WHERE database_id = DB_ID(@ActualDB) AND session_id <> @@SPID;
    
    IF LEN(@KillSQL) > 0
    BEGIN
        PRINT '   - Killing active sessions...';
        BEGIN TRY EXEC(@KillSQL); END TRY BEGIN CATCH END CATCH;
    END

    -- 状态为 RESTORING (通常是从节点被踢出 AG 后的状态) 或 OFFLINE 时，可直接 DROP
    IF @DbState NOT IN ('RESTORING', 'OFFLINE')
    BEGIN
        PRINT '   - Forcing OFFLINE to release OS file locks...';
        BEGIN TRY
            EXEC(N'ALTER DATABASE [' + @ActualDB + N'] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;');
            EXEC(N'ALTER DATABASE [' + @ActualDB + N'] SET OFFLINE WITH ROLLBACK IMMEDIATE;');
            EXEC(N'ALTER DATABASE [' + @ActualDB + N'] SET ONLINE;');
        END TRY
        BEGIN CATCH
            PRINT '   - [WARNING] Failed to cycle OFFLINE/ONLINE. ' + ERROR_MESSAGE();
        END CATCH
    END

    PRINT '   - Dropping...';
    BEGIN TRY
        EXEC(N'DROP DATABASE [' + @ActualDB + N'];');
        PRINT '-> [SUCCESS] Dropped: ' + @ActualDB;
    END TRY
    BEGIN CATCH
        PRINT '-> [FAILED] Could not drop database. Error: ' + ERROR_MESSAGE();
    END CATCH
END
ELSE
BEGIN
    PRINT '-> [SKIP] Not exists: ' + @TargetDB;
END
GO
EOF
        )
        docker exec -i "$CONTAINER_NAME" /opt/mssql-tools/bin/sqlcmd -S "$NODE_IP" -U "$SA_USER" -P "$SA_PASS" -C -y 0 <<< "$DROP_SQL"
    done
}

# ===================== 核心功能 2：一键智能还原 =======================
function restore_databases() {
    echo "----------------------------------------------------------"
    echo "🚀 开始向数据库节点分发并导入选中的数据库..."
    
    for entry in "${SELECTED_DATABASES[@]}"; do
        entry=$(echo "$entry" | tr -d '\r')
        IFS="|" read -r DB_NAME BAK_FILE CUSTOM_DATA CUSTOM_LOG <<< "$entry"

        TARGET_NODE="$PRIMARY_NODE"
        TARGET_LABEL="主节点"

        if [ -n "$SECONDARY_NODE" ]; then
            if [[ "$DB_NAME" == "MGActivity" || "$DB_NAME" == "MGLog" ]]; then
                TARGET_NODE="$SECONDARY_NODE"
                TARGET_LABEL="从节点"
            fi
        fi

        FINAL_BAK_FILE="${BAK_BASE_DIR}/${BAK_FILE}"
        FINAL_DATA_PATH="${CUSTOM_DATA:-$DEFAULT_DATA_PATH}"
        FINAL_LOG_PATH="${CUSTOM_LOG:-$DEFAULT_LOG_PATH}"
        [[ "${FINAL_DATA_PATH}" != */ ]] && FINAL_DATA_PATH="${FINAL_DATA_PATH}/"
        [[ "${FINAL_LOG_PATH}" != */ ]] && FINAL_LOG_PATH="${FINAL_LOG_PATH}/"

        echo "----------------------------------------------------------"
        echo "=> 正在向 [$TARGET_LABEL : $TARGET_NODE] 还原: $DB_NAME"
        
        docker exec -i "$CONTAINER_NAME" mkdir -p "$FINAL_DATA_PATH"
        docker exec -i "$CONTAINER_NAME" mkdir -p "$FINAL_LOG_PATH"

        RESTORE_SQL=$(cat <<EOF
SET NOCOUNT ON;
USE [master];
GO

DECLARE @BackupFile NVARCHAR(512) = N'${FINAL_BAK_FILE}';
DECLARE @NewDBName NVARCHAR(128)  = N'${DB_NAME}';
DECLARE @NewDataPath NVARCHAR(512) = N'${FINAL_DATA_PATH}';
DECLARE @NewLogPath NVARCHAR(512)  = N'${FINAL_LOG_PATH}';

IF OBJECT_ID('tempdb..#BackupFiles') IS NOT NULL DROP TABLE #BackupFiles;
CREATE TABLE #BackupFiles (
    LogicalName NVARCHAR(128), PhysicalName NVARCHAR(260), Type CHAR(1), FileGroupName NVARCHAR(128),
    Size DECIMAL(20,0), MaxSize DECIMAL(20,0), FileId BIGINT, CreateLSN DECIMAL(25,0), DropLSN DECIMAL(25,0),
    UniqueId UNIQUEIDENTIFIER, ReadOnlyLSN DECIMAL(25,0), ReadWriteLSN DECIMAL(25,0), BackupSizeInBytes BIGINT,
    SourceBlockSize INT, FileGroupId INT, LogGroupGUID UNIQUEIDENTIFIER, DifferentialBaseLSN DECIMAL(25,0),
    DifferentialBaseGUID UNIQUEIDENTIFIER, IsReadOnly BIT, IsPresent BIT, TDEThumbprint VARBINARY(32), SnapshotUrl NVARCHAR(360)
);

DECLARE @FileListSQL NVARCHAR(MAX) = N'RESTORE FILELISTONLY FROM DISK = ''' + @BackupFile + '''';
INSERT INTO #BackupFiles EXEC sp_executesql @FileListSQL;

DECLARE @RestoreSQL NVARCHAR(MAX);
SET @RestoreSQL = N'RESTORE DATABASE [' + @NewDBName + '] FROM DISK = ''' + @BackupFile + ''' WITH RECOVERY, REPLACE, ';

SELECT @RestoreSQL = @RestoreSQL + 
    N'MOVE ''' + LogicalName + ''' TO ''' + 
    CASE WHEN Type = 'L' THEN @NewLogPath + @NewDBName + '_' + LogicalName + RIGHT(PhysicalName, CHARINDEX('.', REVERSE(PhysicalName)))
    ELSE @NewDataPath + @NewDBName + '_' + LogicalName + RIGHT(PhysicalName, CHARINDEX('.', REVERSE(PhysicalName))) END + ''','
FROM #BackupFiles;

SET @RestoreSQL = LEFT(@RestoreSQL, LEN(@RestoreSQL) - 1) + ';';

EXEC sp_executesql @RestoreSQL;
GO
EOF
        )
        
        TMP_LOG="/tmp/restore_${DB_NAME}.log"
        > "$TMP_LOG"
        
        docker exec -i "$CONTAINER_NAME" /opt/mssql-tools/bin/sqlcmd -S "$TARGET_NODE" -U "$SA_USER" -P "$SA_PASS" -C -y 0 <<< "$RESTORE_SQL" > "$TMP_LOG" 2>&1 &
        DOCKER_PID=$!
        
        echo "   ⏳ 正在执行还原并监控进度..."

        while true; do
            if grep -qi "successfully processed" "$TMP_LOG"; then
                echo -e "\n[SUCCESS] $DB_NAME restored. (🟢 检测到成功，已自动切断等待)"
                kill -INT $DOCKER_PID 2>/dev/null
                wait $DOCKER_PID 2>/dev/null
                break
            fi
            
            if grep -q "Msg " "$TMP_LOG" && grep -q "Level " "$TMP_LOG"; then
                echo -e "\n[FAILED] $DB_NAME restore encountered an error. (🔴 遇到错误，已中止)"
                cat "$TMP_LOG"
                kill -INT $DOCKER_PID 2>/dev/null
                wait $DOCKER_PID 2>/dev/null
                break
            fi

            if ! kill -0 $DOCKER_PID 2>/dev/null; then
                if grep -qi "successfully processed" "$TMP_LOG"; then
                    echo -e "\n[SUCCESS] $DB_NAME restored."
                else
                    echo -e "\n[FAILED] $DB_NAME restore exited unexpectedly."
                    cat "$TMP_LOG"
                fi
                break
            fi

            sleep 2
        done
        
        rm -f "$TMP_LOG"
    done
}

# ===================== 交互式菜单 =======================
clear
echo "=========================================================="
echo "    SQL Server 数据库自动化运维工具 (智能还原 / 清理)"
echo "=========================================================="
echo "请选择要执行的操作："
echo "  [1] 🚀 导入 (Restore) 数据库 (支持按需单库/多库/全库)"
echo "  [2] 🗑️  清理 (Drop) 数据库 (支持按需单库/多库/全库)"
echo "  [0] ❌ 退出脚本"
echo "=========================================================="
read -p "👉 请输入选项 (0-2): " ACTION_CHOICE

case $ACTION_CHOICE in
    1)
        select_databases "还原"
        if [ ${#SELECTED_DATABASES[@]} -eq 0 ]; then
            echo "❌ 未选择任何有效的数据库序号，还原操作已取消。"
            exit 0
        fi
        
        restore_databases
        echo "🎉 所选数据库还原任务流转结束！"
        ;;
    2)
        select_databases "清理"
        if [ ${#SELECTED_DATABASES[@]} -eq 0 ]; then
            echo "❌ 未选择任何有效的数据库序号，清理操作已取消。"
            exit 0
        fi

        echo ""
        echo "⚠️  高危操作警告 ⚠️"
        echo "您正在执行【删除】操作！这将会从集群节点中物理清空以下选中的数据库："
        for entry in "${SELECTED_DATABASES[@]}"; do
            entry=$(echo "$entry" | tr -d '\r')
            IFS="|" read -r DB_NAME _ _ _ <<< "$entry"
            echo "   👉 $DB_NAME"
        done
        echo "----------------------------------------------------------"
        read -p "🚨 确认删除请大写输入 'YES': " CONFIRM_TEXT
        
        if [ "$CONFIRM_TEXT" == "YES" ]; then
            # 第一步：先连接主节点，找出选中的库哪些在 AG 组，统统剥离
            remove_dbs_from_ag "$PRIMARY_NODE"
            
            # 第二步：连接主节点，强制下线并物理删库
            drop_databases "$PRIMARY_NODE" "主节点"
            
            # 第三步：如果有从节点，去从节点进行清理
            if [ -n "$SECONDARY_NODE" ]; then
                drop_databases "$SECONDARY_NODE" "从节点"
            else
                echo "💡 未配置从节点IP，单机模式清理完成。"
            fi
            echo "🎉 所选数据库清理任务执行结束！"
        else
            echo "❌ 输入不正确或已取消，退出执行。"
            exit 0
        fi
        ;;
    0)
        echo "👋 拜拜！"
        exit 0
        ;;
    *)
        echo "❌ 无效选项，请重新运行脚本。"
        exit 1
        ;;
esac