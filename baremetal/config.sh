#!/usr/bin/env bash

BM_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BM_ROOT=$(cd -- "$BM_DIR/.." && pwd)
NODES_FILE="$BM_DIR/servers/nodes.tsv"
LOG_DIR_LOCAL="$BM_DIR/logs"
STATE_DIR="$BM_DIR/state"
MOUNT_DISK_SCRIPT="$BM_DIR/mount_disk.sh"

# SSH 仅供部署控制端连接裸机节点使用。
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_KEY="${SSH_KEY:-$BM_ROOT/docker/pem/mssql.pem}"

SA_USER="sa"
SQL_PORT="1433"
HADR_PORT="5022"

# 核心业务库 AG 组（方案一：mssql-1 主 -> mssql-2 同步从 -> 可选 mssql-3 异步从）
AG_NAME="ClusterAG"
AG_SYNC_MODE="SYNCHRONOUS_COMMIT"

# 日志/活动库 AG 组（仅 3 节点时启用，方案一：mssql-2 主 -> mssql-3 异步从；2 节点时两库独立放在 mssql-2）
LOG_AG_NAME="LogAG"
LOG_AG_SYNC_MODE="ASYNCHRONOUS_COMMIT"

# 这些目录必须位于已挂载的存储上或已创建目录。脚本只检查，不会格式化磁盘。
DATA_DIR="/data/mssql/data"
LOG_DIR="/data/mssql/log"
BACKUP_DIR="/nas/dbbak"
DUMP_DIR="/data/mssql/dump"
ERRORLOG_FILE="/data/mssql/log/errorlog"
DATA_MOUNT="/data"
LOG_MOUNT="/data"
BACKUP_MOUNT="/nas"
EXTRA_LOG_MOUNT="/log"
SQL_MEMORY_LIMIT_MB="0" # 0 表示使用 SQL Server 默认内存策略。

AG_DBS=("MGCenter" "MGGame" "MGMatch" "MGStock" "MGUsers")
LOG_AG_DBS=("MGActivity" "MGLog")
NON_AG_DBS=("MGActivity" "MGLog")
DATABASES=(
    "MGCenter|MGCenter.bak||"
    "MGGame|MGGame.bak|/data/mssql/data|/data/mssql/data"
    "MGMatch|MGMatch.bak||"
    "MGStock|MGStock.bak||"
    "MGUsers|MGUsers.bak||"
    "MGActivity|MGActivity.bak|/log|/log"
    "MGLog|MGLog.bak|/log|/log"
)

SQLCMD_BIN=""
SA_PASS=""