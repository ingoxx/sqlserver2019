#!/bin/bash

# ############## 公共配置 ##############
export PEM="./pem/mssql.pem"
export USER="root"
export PORT=22
export DBUSER="sa"
export DBPASSWD="MyC0am9l&xP@sFsw0rd"
export DBPORT=1433

export SA_USER="sa"
export SA_PASS="MyC0am9l&xP@sFsw0rd"
export CONTAINER_NAME="mssql-1" # 运行 sqlcmd 工具所在的本地容器名称
export PRIMARY_NODE="mssql-1,1433"      # 主节点 IP
export SECONDARY_NODE="mssql-2,1433"    # 从节点1 IP
export ASYNC_SECONDARY_NODES=("mssql-3,1433") # 纯异步从节点的 Login 同步目标；扩容后按实际节点维护

# ############## 用户授权配置 ##############
export NON_AG_DBS=("MGActivity" "MGLog") # 不在可用性组 (AG) 中的数据库列表
export AG_DBS=("MGCenter" "MGGame" "MGMatch" "MGStock" "MGUsers") # 在可用性组 (AG) 中的数据库列表
export USERS=(
    "web|Qhhw2020@1|OWNER|0x112233445566778899AABBCCDDEEFF14"    # web赋予三项全能
    "game|Qhhw2020@2|OWNER|0x112233445566778899AABBCCDDEEFF25"   # game赋予三项全能
    "readweb|Qhhw2020@3|RO|0x112233445566778899AABBCCDDEEFF36"   # readweb仅查
)

# ############## 还原数据库配置 ############## 
export BAK_BASE_DIR="/db" # 基础路径配置 (全部为【容器内部】的路径)
export DEFAULT_DATA_PATH="/var/opt/mssql/data" # 基础路径配置 (全部为【容器内部】的路径)
export DEFAULT_LOG_PATH="/var/opt/mssql/data" # 基础路径配置 (全部为【容器内部】的路径)
export DATABASES=(
    "MGCenter|MGCenter.bak||"
    "MGGame|MGGame.bak||"
    "MGMatch|MGMatch.bak||"
    "MGStock|MGStock.bak||"
    "MGUsers|MGUsers.bak||"
    "MGActivity|MGActivity.bak|/log|/log"
    "MGLog|MGLog.bak|/log|/log"
) # 任务列表配置 (数据库名|备份文件名|自定义数据目录|自定义日志目录)

# ############## 本机环境配置 ##############
export NIC="ens5" # 需要更改成对应的网卡名称
export DB_BAK_PREFIX="in-" # 数据库备份目录前缀配置