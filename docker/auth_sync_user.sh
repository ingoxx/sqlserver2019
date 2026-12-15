#!/bin/bash

# 补充错误日志函数（修复原脚本找不到 val.sh 时 log_err 未定义的报错）
log_err() { echo -e "\033[31m[ERROR] $1\033[0m"; }

# 引入外部全局变量配置文件 val.sh
if [ ! -f "./val.sh" ]; then
    log_err "未找到配置文件 ./val.sh，请确认文件是否存在！"
    exit 1
fi
source ./val.sh

# ========================================================
# SQL Server - 批量多用户创建/回收自动化脚本 (显式多权限勾选版)
# 支持角色：
#   PRIMARY    - 主节点 (Login + NON_AG_DBS + AG_DBS)
#   SECONDARY  - 从节点1 / AG2主副本 (Login + NON_AG_DBS)
#   LOGIN_ONLY - 纯异步从节点 (仅操作实例级 Login，跳过所有库级操作)
# ========================================================

# PRIMARY_NODE="mssql-1,1433"               # 主节点 IP
# SECONDARY_NODE="mssql-2,1433"             # 从节点 1 (单机填 "", 主从填实际IP)
# ASYNC_SECONDARY_NODES=("mssql-3,1433")    # 纯异步从节点数组 (无则填 ())
# CONTAINER_NAME="mssql-1"
# SA_USER="sa"
# SA_PASS="MyC0am9l&xP@sFsw0rd"

# 数据库分类
# AG_DBS=("MGCenter" "MGGame" "MGMatch" "MGStock" "MGUsers")
# NON_AG_DBS=("MGActivity" "MGLog")

# 权限矩阵
# 格式: 用户名|密码|权限级别(OWNER / RW / RO)|16字节唯一SID
# OWNER = 自动同时勾选 db_owner, db_datareader, db_datawriter
# RW    = 自动同时勾选 db_datareader, db_datawriter
# RO    = 仅勾选 db_datareader
# USERS=(
#     "web|Qhhw2020@1|OWNER|0x112233445566778899AABBCCDDEEFF14"    # web赋予三项全能
#     "game|Qhhw2020@2|OWNER|0x112233445566778899AABBCCDDEEFF25"   # game赋予三项全能
#     "readweb|Qhhw2020@3|RO|0x112233445566778899AABBCCDDEEFF36"   # readweb仅查
# )

# ===================== 核心函数：生成 [授权] SQL =======================
generate_create_sql() {
    local NODE_ROLE=$1
    
    cat <<EOF
SET NOCOUNT ON;
USE [master];
GO
EOF

    # 1. 创建登录名（所有角色节点均需执行，确保 SID 完全一致）
    for entry in "${USERS[@]}"; do
        entry=$(echo "$entry" | tr -d '\r')
        IFS="|" read -r U_NAME U_PASS U_ROLE U_SID <<< "$entry"
        cat <<EOF
IF SUSER_ID('${U_NAME}') IS NULL
    CREATE LOGIN [${U_NAME}] WITH PASSWORD = '${U_PASS}', CHECK_POLICY = OFF, SID = ${U_SID};
GO
EOF
    done

    # 2. 处理 [非同步库 / AG2库] (NON_AG_DBS) - 纯只读从节点 (LOGIN_ONLY) 跳过
    if [ "$NODE_ROLE" != "LOGIN_ONLY" ]; then
        for db in "${NON_AG_DBS[@]}"; do
            db=$(echo "$db" | tr -d '\r')
            cat <<EOF
IF DB_ID('${db}') IS NOT NULL
   AND DATABASEPROPERTYEX('${db}', 'Updateability') = 'READ_WRITE'
   AND ISNULL(sys.fn_hadr_is_primary_replica('${db}'), 1) = 1
BEGIN
    EXEC('
        USE [${db}];
EOF
            for entry in "${USERS[@]}"; do
                entry=$(echo "$entry" | tr -d '\r')
                IFS="|" read -r U_NAME U_PASS U_ROLE U_SID <<< "$entry"
                cat <<EOF
        IF NOT EXISTS (SELECT * FROM sys.database_principals WHERE name = ''${U_NAME}'')
            CREATE USER [${U_NAME}] FOR LOGIN [${U_NAME}];
EOF
                # 智能判定权限级别，模拟控制面板同时勾选多个角色框
                if [ "$U_ROLE" == "OWNER" ]; then
                    cat <<EOF
        ALTER ROLE db_owner ADD MEMBER [${U_NAME}];
        ALTER ROLE db_datareader ADD MEMBER [${U_NAME}];
        ALTER ROLE db_datawriter ADD MEMBER [${U_NAME}];
EOF
                elif [ "$U_ROLE" == "RW" ]; then
                    cat <<EOF
        ALTER ROLE db_datareader ADD MEMBER [${U_NAME}];
        ALTER ROLE db_datawriter ADD MEMBER [${U_NAME}];
EOF
                else
                    cat <<EOF
        ALTER ROLE db_datareader ADD MEMBER [${U_NAME}];
EOF
                fi
            done
            cat <<EOF
    ');
END
GO
EOF
        done
    fi

    # 3. 处理 [同步库] (AG_DBS) - 仅在 PRIMARY 节点执行
    if [ "$NODE_ROLE" == "PRIMARY" ]; then
        for db in "${AG_DBS[@]}"; do
            db=$(echo "$db" | tr -d '\r')
            cat <<EOF
IF DB_ID('${db}') IS NOT NULL
   AND DATABASEPROPERTYEX('${db}', 'Updateability') = 'READ_WRITE'
   AND ISNULL(sys.fn_hadr_is_primary_replica('${db}'), 1) = 1
BEGIN
    EXEC('
        USE [${db}];
EOF
            for entry in "${USERS[@]}"; do
                entry=$(echo "$entry" | tr -d '\r')
                IFS="|" read -r U_NAME U_PASS U_ROLE U_SID <<< "$entry"
                cat <<EOF
        IF NOT EXISTS (SELECT * FROM sys.database_principals WHERE name = ''${U_NAME}'')
            CREATE USER [${U_NAME}] FOR LOGIN [${U_NAME}];
EOF
                # 智能判定权限级别，模拟控制面板同时勾选多个角色框
                if [ "$U_ROLE" == "OWNER" ]; then
                    cat <<EOF
        ALTER ROLE db_owner ADD MEMBER [${U_NAME}];
        ALTER ROLE db_datareader ADD MEMBER [${U_NAME}];
        ALTER ROLE db_datawriter ADD MEMBER [${U_NAME}];
EOF
                elif [ "$U_ROLE" == "RW" ]; then
                    cat <<EOF
        ALTER ROLE db_datareader ADD MEMBER [${U_NAME}];
        ALTER ROLE db_datawriter ADD MEMBER [${U_NAME}];
EOF
                else
                    cat <<EOF
        ALTER ROLE db_datareader ADD MEMBER [${U_NAME}];
EOF
                fi
            done
            cat <<EOF
    ');
END
GO
EOF
        done
    fi
}

# ===================== 核心函数：生成 [清理/删除] SQL =======================
generate_drop_sql() {
    local NODE_ROLE=$1
    
    cat <<EOF
SET NOCOUNT ON;
EOF

    # 1. 深入 [非同步库 / AG2库] 踢除用户 - 纯只读从节点 (LOGIN_ONLY) 跳过
    if [ "$NODE_ROLE" != "LOGIN_ONLY" ]; then
        for db in "${NON_AG_DBS[@]}"; do
            db=$(echo "$db" | tr -d '\r')
            cat <<EOF
IF DB_ID('${db}') IS NOT NULL
   AND DATABASEPROPERTYEX('${db}', 'Updateability') = 'READ_WRITE'
   AND ISNULL(sys.fn_hadr_is_primary_replica('${db}'), 1) = 1
BEGIN
    EXEC('
        USE [${db}];
EOF
            for entry in "${USERS[@]}"; do
                entry=$(echo "$entry" | tr -d '\r')
                IFS="|" read -r U_NAME U_PASS U_ROLE U_SID <<< "$entry"
                cat <<EOF
        IF EXISTS (SELECT * FROM sys.database_principals WHERE name = ''${U_NAME}'')
        BEGIN
            PRINT ''   -> Dropping user [${U_NAME}] from DB: [${db}]'';
            DROP USER [${U_NAME}];
        END
EOF
            done
            cat <<EOF
    ');
END
GO
EOF
        done
    fi

    # 2. 深入 [同步库] 踢除用户 - 仅在 PRIMARY 节点执行
    if [ "$NODE_ROLE" == "PRIMARY" ]; then
        for db in "${AG_DBS[@]}"; do
            db=$(echo "$db" | tr -d '\r')
            cat <<EOF
IF DB_ID('${db}') IS NOT NULL
   AND DATABASEPROPERTYEX('${db}', 'Updateability') = 'READ_WRITE'
   AND ISNULL(sys.fn_hadr_is_primary_replica('${db}'), 1) = 1
BEGIN
    EXEC('
        USE [${db}];
EOF
            for entry in "${USERS[@]}"; do
                entry=$(echo "$entry" | tr -d '\r')
                IFS="|" read -r U_NAME U_PASS U_ROLE U_SID <<< "$entry"
                cat <<EOF
        IF EXISTS (SELECT * FROM sys.database_principals WHERE name = ''${U_NAME}'')
        BEGIN
            PRINT ''   -> Dropping user [${U_NAME}] from DB: [${db}]'';
            DROP USER [${U_NAME}];
        END
EOF
            done
            cat <<EOF
    ');
END
GO
EOF
        done
    fi

    # 3. 彻底删除实例级的 Login 登录名（所有角色节点均需执行）
    cat <<EOF
USE [master];
GO
EOF
    for entry in "${USERS[@]}"; do
        entry=$(echo "$entry" | tr -d '\r')
        IFS="|" read -r U_NAME U_PASS U_ROLE U_SID <<< "$entry"
        cat <<EOF
IF SUSER_ID('${U_NAME}') IS NOT NULL
BEGIN
    PRINT '-> Dropping login [${U_NAME}] from Instance.';
    DROP LOGIN [${U_NAME}];
END
GO
EOF
    done
}

# ===================== 交互式菜单核心 =======================

SQLCMD_PREFIX="docker exec -i $CONTAINER_NAME /opt/mssql-tools/bin/sqlcmd"

clear
echo "=========================================================="
echo "    SQL Server 数据库多账号权限自动化工具"
echo "=========================================================="
echo "请选择要执行的操作："
echo "  [1] 🚀 一键创建并授权用户 (Create & Sync)"
echo "  [2] 🗑️  一键回收并删除用户 (Drop & Cleanup)"
echo "  [0] ❌ 退出脚本"
echo "=========================================================="
read -p "👉 请输入选项 (0-2): " ACTION_CHOICE

case $ACTION_CHOICE in
    1)
        echo "-------------------------------------------------"
        echo "🚀 [阶段 1] 向 主节点 ($PRIMARY_NODE) 发送多用户授权指令..."
        generate_create_sql PRIMARY | $SQLCMD_PREFIX -S "$PRIMARY_NODE" -U "$SA_USER" -P "$SA_PASS" -C -y 0
        if [ ${PIPESTATUS[1]} -eq 0 ]; then echo "✅ 主节点授权成功！"; else echo "❌ 主节点授权失败"; exit 1; fi

        if [ -n "$SECONDARY_NODE" ]; then
            echo "🚀 [阶段 2] 向 从节点 1 ($SECONDARY_NODE) 发送补充授权指令..."
            generate_create_sql SECONDARY | $SQLCMD_PREFIX -S "$SECONDARY_NODE" -U "$SA_USER" -P "$SA_PASS" -C -y 0
            if [ ${PIPESTATUS[1]} -eq 0 ]; then echo "✅ 从节点 1 补充授权成功！"; else echo "❌ 从节点 1 补充授权失败"; fi
        fi

        if [ ${#ASYNC_SECONDARY_NODES[@]} -gt 0 ]; then
            for async_node in "${ASYNC_SECONDARY_NODES[@]}"; do
                async_node=$(echo "$async_node" | xargs)
                [ -z "$async_node" ] && continue
                echo "🚀 [阶段 3] 向 纯异步从节点 ($async_node) 发送实例级登录名(Login)同步指令..."
                generate_create_sql LOGIN_ONLY | $SQLCMD_PREFIX -S "$async_node" -U "$SA_USER" -P "$SA_PASS" -C -y 0
                if [ ${PIPESTATUS[1]} -eq 0 ]; then echo "✅ 纯异步从节点 ($async_node) Login 同步成功！"; else echo "❌ 纯异步从节点 ($async_node) Login 同步失败"; fi
            done
        fi
        echo "🎉 所有的账号权限已全部精准下发！"
        ;;
    2)
        echo ""
        echo "⚠️  操作警告 ⚠️"
        echo "这将会从服务器的所有数据库中移除列表里配置的用户 (${USERS[*]:0:15}...)！"
        read -p "👉 确认清理请大写输入 'YES': " CONFIRM_TEXT
        
        if [ "$CONFIRM_TEXT" == "YES" ]; then
            echo "-------------------------------------------------"
            echo "🗑️  [阶段 1] 正在主节点 ($PRIMARY_NODE) 清理用户..."
            generate_drop_sql PRIMARY | $SQLCMD_PREFIX -S "$PRIMARY_NODE" -U "$SA_USER" -P "$SA_PASS" -C -y 0
            if [ ${PIPESTATUS[1]} -eq 0 ]; then echo "✅ 主节点清理成功！"; else echo "❌ 主节点清理失败"; exit 1; fi

            if [ -n "$SECONDARY_NODE" ]; then
                echo "🗑️  [阶段 2] 正在从节点 1 ($SECONDARY_NODE) 清理用户..."
                generate_drop_sql SECONDARY | $SQLCMD_PREFIX -S "$SECONDARY_NODE" -U "$SA_USER" -P "$SA_PASS" -C -y 0
                if [ ${PIPESTATUS[1]} -eq 0 ]; then echo "✅ 从节点 1 清理成功！"; else echo "❌ 从节点 1 清理失败"; fi
            fi

            if [ ${#ASYNC_SECONDARY_NODES[@]} -gt 0 ]; then
                for async_node in "${ASYNC_SECONDARY_NODES[@]}"; do
                    async_node=$(echo "$async_node" | xargs)
                    [ -z "$async_node" ] && continue
                    echo "🗑️  [阶段 3] 正在纯异步从节点 ($async_node) 清理实例级登录名(Login)..."
                    generate_drop_sql LOGIN_ONLY | $SQLCMD_PREFIX -S "$async_node" -U "$SA_USER" -P "$SA_PASS" -C -y 0
                    if [ ${PIPESTATUS[1]} -eq 0 ]; then echo "✅ 纯异步从节点 ($async_node) Login 清理成功！"; else echo "❌ 纯异步从节点 ($async_node) Login 清理失败"; fi
                done
            fi
            echo "🎉 所有的账号及权限已成功回收！"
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