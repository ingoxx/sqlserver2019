#!/usr/bin/env bash

DK_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DK_ROOT=$(cd -- "$DK_DIR/.." && pwd)
NODES_FILE="$DK_DIR/servers/nodes.tsv"
LOG_DIR_LOCAL="$DK_DIR/logs"
STATE_DIR="$DK_DIR/state"
MOUNT_DISK_SCRIPT="$DK_DIR/mount_disk.sh"

# SSH 仅供部署控制端连接各 Docker 节点使用。
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_KEY="${SSH_KEY:-$DK_DIR/pem/mssql.pem}"

# SQL Server 账户与端口
SA_USER="sa"
SQL_PORT="1433"
HADR_PORT="5022"

# Docker 与 Swarm 配置
DOCKER_IMAGE="${DOCKER_IMAGE:-mcr.microsoft.com/mssql/server:2019-latest}"
DOCKER_CONTAINER_NAME="${DOCKER_CONTAINER_NAME:-mssql-server}"
DOCKER_COMPOSE_DIR="${DOCKER_COMPOSE_DIR:-/opt/mssql-docker}"
SWARM_NETWORK="${SWARM_NETWORK:-mssql-ag-net}"
SWARM_SUBNET="${SWARM_SUBNET:-10.209.0.0/24}"
DOCKER_TZ="${DOCKER_TZ:-Asia/Shanghai}"
MSSQL_UID="10001"
MSSQL_GID="0"

# 核心业务库 AG 组（方案一：mssql-1 主 -> mssql-2 同步从 -> 可选 mssql-3 异步从）
AG_NAME="ClusterAG"
AG_SYNC_MODE="SYNCHRONOUS_COMMIT"

# 日志/活动库 AG 组（仅 3 节点时启用，方案一：mssql-2 主 -> mssql-3 异步从；2 节点时两库独立放在 mssql-2）
LOG_AG_NAME="LogAG"
LOG_AG_SYNC_MODE="ASYNCHRONOUS_COMMIT"

# 宿主机持久化目录（分别映射容器 /var/opt/mssql 下的 data/log/secrets/certs/mssql.conf，并保持业务路径 1:1 映射）
# 脚本只检查挂载/目录是否存在，不会自动格式化磁盘。
DATA_DIR="/data/mssql/data"
LOG_DIR="/data/mssql/log"
SECRETS_DIR="/data/mssql/secrets"
CERTS_DIR="/data/mssql/certs"
MSSQL_CONF_FILE="/data/mssql/mssql.conf"
BACKUP_DIR="/nas/dbbak"
DUMP_DIR="/data/mssql/dump"
ERRORLOG_FILE="/data/mssql/log/errorlog"
DATA_MOUNT="/data"
LOG_MOUNT="/data"
BACKUP_MOUNT="/nas"
EXTRA_LOG_MOUNT="/log"
SQL_MEMORY_LIMIT_MB="0" # 0 表示使用 SQL Server 默认内存策略；4G 内存测试节点建议改为 2048。

# 修改Docker Root Dir
DOCKER_VOL_DIR="/data/docker"

AG_DBS=("MGCenter" "MGGame" "MGMatch" "MGStock" "MGUsers")
LOG_AG_DBS=("MGActivity" "MGLog")
NON_AG_DBS=("MGActivity" "MGLog")
DATABASES=(
    "MGCenter|MGCenter.bak||"
    "MGGame|MGGame.bak||"
    "MGMatch|MGMatch.bak||"
    "MGStock|MGStock.bak||"
    "MGUsers|MGUsers.bak||"
    "MGActivity|MGActivity.bak|/log|/log"
    "MGLog|MGLog.bak|/log|/log"
)

SQLCMD_BIN=""
SA_PASS=""