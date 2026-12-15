#!/usr/bin/env bash

_BM_ENV_SSH_KEY=${SSH_KEY:-}
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/config.sh"
SSH_ENV_FILE="$STATE_DIR/ssh.env"

log_info() { printf '[INFO] %s\n' "$*"; }
log_warn() { printf '[WARN] %s\n' "$*" >&2; }
log_err() { printf '[ERROR] %s\n' "$*" >&2; }

load_ssh_config() {
    local SAVED_SSH_KEY=''
    if [[ -z "$_BM_ENV_SSH_KEY" && -s "$SSH_ENV_FILE" ]]; then
        if [[ -f "$SSH_ENV_FILE" && ! -L "$SSH_ENV_FILE" \
            && $(stat -c '%a' "$SSH_ENV_FILE") == 600 \
            && $(stat -c '%u' "$SSH_ENV_FILE") == 0 ]]; then
            source "$SSH_ENV_FILE"
            [[ -n "${SAVED_SSH_KEY:-}" ]] && SSH_KEY=$SAVED_SSH_KEY
        fi
    fi
}

save_ssh_config() {
    mkdir -p -m 700 "$STATE_DIR"
    (umask 077; printf 'SAVED_SSH_KEY=%q\n' "$SSH_KEY" > "$SSH_ENV_FILE")
    chmod 600 "$SSH_ENV_FILE"
}

load_ssh_config

init_logging() {
    local name=${1:?log name required} stamp log_file
    mkdir -p -m 700 "$LOG_DIR_LOCAL"
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    log_file="$LOG_DIR_LOCAL/${name}_${stamp}_$$.log"
    (umask 077; : > "$log_file")
    chmod 600 "$log_file"
    exec > >(tee -a "$log_file") 2>&1
    log_info "日志文件：$log_file"
}

password_policy_ok() {
    local password=$1 classes=0
    ((${#password} >= 8)) || return 1
    [[ "$password" =~ [a-z] ]] && classes=$((classes + 1))
    [[ "$password" =~ [A-Z] ]] && classes=$((classes + 1))
    [[ "$password" =~ [0-9] ]] && classes=$((classes + 1))
    [[ "$password" =~ [^a-zA-Z0-9] ]] && classes=$((classes + 1))
    ((classes >= 3))
}

is_valid_ipv4() {
    local address=${1:-} octet
    local -a octets=()
    [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
}

validate_baremetal_config() {
    local path entry _db _bak custom_data custom_log
    for path in "$DATA_DIR" "$LOG_DIR" "$BACKUP_DIR" "$DUMP_DIR" "$ERRORLOG_FILE" \
        "$DATA_MOUNT" "$LOG_MOUNT" "$BACKUP_MOUNT" "$EXTRA_LOG_MOUNT"; do
        [[ "$path" =~ ^/[A-Za-z0-9._/-]+$ ]] || { log_err "路径必须是绝对路径，且只包含字母、数字、点、下划线、斜线或连字符：$path"; return 1; }
        [[ "$path" != *'/../'* && "$path" != */.. && "$path" != *'/./'* ]] || { log_err "路径不能包含 . 或 .. 路径片段：$path"; return 1; }
    done
    for entry in "${DATABASES[@]}"; do
        IFS='|' read -r _db _bak custom_data custom_log <<< "$entry"
        for path in "$custom_data" "$custom_log"; do
            [[ -z "$path" ]] && continue
            [[ "$path" =~ ^/[A-Za-z0-9._/-]+$ ]] || { log_err "DATABASES 自定义路径非法：$path"; return 1; }
            [[ "$path" != *'/../'* && "$path" != */.. && "$path" != *'/./'* ]] || { log_err "DATABASES 自定义路径不能包含 . 或 ..：$path"; return 1; }
        done
    done
    [[ "$DATA_DIR" == "$DATA_MOUNT" || "$DATA_DIR" == "$DATA_MOUNT/"* ]] || { log_err 'DATA_DIR 必须位于 DATA_MOUNT 下。'; return 1; }
    [[ "$LOG_DIR" == "$LOG_MOUNT" || "$LOG_DIR" == "$LOG_MOUNT/"* ]] || { log_err 'LOG_DIR 必须位于 LOG_MOUNT 下。'; return 1; }
    [[ "$BACKUP_DIR" == "$BACKUP_MOUNT" || "$BACKUP_DIR" == "$BACKUP_MOUNT/"* ]] || { log_err 'BACKUP_DIR 必须位于 BACKUP_MOUNT 下。'; return 1; }
    [[ "$ERRORLOG_FILE" == "$LOG_DIR/"* ]] || { log_err 'ERRORLOG_FILE 必须位于 LOG_DIR 下。'; return 1; }
    [[ "$DUMP_DIR" == "$DATA_MOUNT" || "$DUMP_DIR" == "$DATA_MOUNT/"* || "$DUMP_DIR" == "$LOG_MOUNT" || "$DUMP_DIR" == "$LOG_MOUNT/"* ]] || { log_err 'DUMP_DIR 必须位于数据盘或日志盘挂载点下。'; return 1; }
    [[ "$SQL_MEMORY_LIMIT_MB" == 0 || "$SQL_MEMORY_LIMIT_MB" =~ ^[1-9][0-9]*$ ]] || { log_err 'SQL_MEMORY_LIMIT_MB 必须是 0 或不带前导零的正整数。'; return 1; }
    [[ "$SQL_PORT" =~ ^[0-9]+$ && "$HADR_PORT" =~ ^[0-9]+$ && "$SSH_PORT" =~ ^[0-9]+$ ]] || { log_err 'SSH、SQL 和 HADR 端口必须是数字。'; return 1; }
    ((10#$SQL_PORT > 0 && 10#$SQL_PORT <= 65535 && 10#$HADR_PORT > 0 && 10#$HADR_PORT <= 65535 && 10#$SSH_PORT > 0 && 10#$SSH_PORT <= 65535)) || { log_err 'SSH、SQL 和 HADR 端口必须在 1-65535 范围内。'; return 1; }
    sql_ident "$AG_NAME" >/dev/null || return 1
    [[ "$SSH_USER" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]] || { log_err 'SSH_USER 格式无效。'; return 1; }
}

sql_ident() {
    local value=${1:?identifier required}
    [[ "$value" =~ ^[A-Za-z0-9_@#.-]{1,128}$ ]] || { log_err "不支持的 SQL 标识符：$value"; return 1; }
    printf '[%s]' "$value"
}

sql_literal() {
    local value=${1-}
    value=${value//\'/\'\'}
    printf "N'%s'" "$value"
}

find_sqlcmd() {
    if [[ -n "$SQLCMD_BIN" && -x "$SQLCMD_BIN" ]]; then return 0; fi
    for candidate in /opt/mssql-tools18/bin/sqlcmd /opt/mssql-tools/bin/sqlcmd; do
        if [[ -x "$candidate" ]]; then SQLCMD_BIN=$candidate; return 0; fi
    done
    if command -v sqlcmd >/dev/null 2>&1; then
        SQLCMD_BIN=$(command -v sqlcmd)
        return 0
    fi
    log_err '未找到 sqlcmd。请先运行裸机部署入口安装 SQL 命令行工具。'
    return 1
}

prompt_sa_password() {
    local first second
    while true; do
        read -r -s -p '请输入 SQL Server sa 密码: ' first; printf '\n'
        read -r -s -p '请再次输入 sa 密码: ' second; printf '\n'
        if [[ -z "$first" || "$first" != "$second" ]]; then
            log_warn '密码为空或两次输入不一致，请重试。'
            continue
        fi
        SA_PASS=$first
        unset first second
        return 0
    done
}

sql_run_file() {
    local server=$1 sql_file=$2 database=${3:-master}
    [[ -r "$sql_file" ]] || { log_err "SQL 文件不可读：$sql_file"; return 1; }
    find_sqlcmd || return 1
    [[ -n "$SA_PASS" ]] || { log_err '尚未取得 SQL Server 凭据。'; return 1; }
    SQLCMDPASSWORD="$SA_PASS" "$SQLCMD_BIN" \
        -S "${server},${SQL_PORT}" -U "$SA_USER" -d "$database" -C -b -V 11 -r 1 \
        -i "$sql_file"
}

sql_run_text() {
    local server=$1 sql_text=$2 database=${3:-master} sql_file tmp_root
    tmp_root=${BM_RUN_TMP:-$STATE_DIR/tmp}
    mkdir -p -m 700 "$tmp_root"
    sql_file=$(mktemp "$tmp_root/sql.XXXXXX")
    chmod 600 "$sql_file"
    printf '%s\n' "$sql_text" > "$sql_file"
    if sql_run_file "$server" "$sql_file" "$database"; then
        rm -f -- "$sql_file"
    else
        rm -f -- "$sql_file"
        log_err 'SQL 执行失败；包含敏感内容的临时 SQL 已删除。'
        return 1
    fi
}

sql_query() {
    local server=$1 database=$2 query=$3
    find_sqlcmd || return 1
    [[ -n "$SA_PASS" ]] || { log_err '尚未取得 SQL Server 凭据。'; return 1; }
    SQLCMDPASSWORD="$SA_PASS" "$SQLCMD_BIN" \
        -S "${server},${SQL_PORT}" -U "$SA_USER" -d "$database" \
        -C -b -V 11 -r 1 -h -1 -W -Q "$query"
}

sql_database_exists() {
    local server=$1 database=$2 result
    result=$(sql_query "$server" master \
        "SET NOCOUNT ON; SELECT CASE WHEN DB_ID($(sql_literal "$database")) IS NULL THEN 0 ELSE 1 END;") || return 2
    case "${result//[[:space:]]/}" in
        1) return 0 ;;
        0) return 1 ;;
        *) log_err "无法确认数据库 $database 是否存在于 $server。"; return 2 ;;
    esac
}

ssh_run() {
    local host=$1 remote_command=$2
    [[ -f "$SSH_KEY" ]] || { log_err "SSH 密钥不存在：$SSH_KEY"; return 1; }
    ssh -p "$SSH_PORT" -i "$SSH_KEY" \
        -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
        "$SSH_USER@$host" "$remote_command"
}

ssh_test() {
    local host=$1 remote_uid
    [[ -f "$SSH_KEY" ]] || { log_err "SSH 密钥不存在：$SSH_KEY"; return 1; }
    remote_uid=$(ssh -p "$SSH_PORT" -i "$SSH_KEY" \
        -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
        "$SSH_USER@$host" 'id -u' 2>/dev/null) || return 1
    [[ "${remote_uid//[[:space:]]/}" == 0 ]]
}

ssh_interactive() {
    local host=$1
    [[ -f "$SSH_KEY" ]] || { log_err "SSH 密钥不存在：$SSH_KEY"; return 1; }
    ssh -tt -p "$SSH_PORT" -i "$SSH_KEY" \
        -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
        "$SSH_USER@$host" </dev/tty >/dev/tty 2>/dev/tty
}

scp_to() {
    local host=$1 source_path=$2 destination=$3
    [[ -f "$SSH_KEY" ]] || { log_err "SSH 密钥不存在：$SSH_KEY"; return 1; }
    scp -P "$SSH_PORT" -i "$SSH_KEY" \
        -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
        "$source_path" "$SSH_USER@$host:$destination"
}

scp_from() {
    local host=$1 source_path=$2 destination=$3
    [[ -f "$SSH_KEY" ]] || { log_err "SSH 密钥不存在：$SSH_KEY"; return 1; }
    scp -P "$SSH_PORT" -i "$SSH_KEY" \
        -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
        "$SSH_USER@$host:$source_path" "$destination"
}

confirm_exact() {
    local expected=$1 prompt=$2 answer
    read -r -p "$prompt (输入 $expected 确认): " answer
    [[ "$answer" == "$expected" ]]
}

load_nodes() {
    local ip hostname role primary_count=0 secondary_count=0
    local -A seen_ips=() seen_names=()
    BM_NODE_IPS=()
    BM_NODE_NAMES=()
    BM_NODE_ROLES=()
    [[ -s "$NODES_FILE" ]] || { log_err "节点清单不存在或为空：$NODES_FILE"; return 1; }
    while IFS=$'\t' read -r ip hostname role || [[ -n "$ip" ]]; do
        [[ -z "$ip" || "$ip" == \#* ]] && continue
        is_valid_ipv4 "$ip" || { log_err "节点清单中的 IP 无效：$ip"; return 1; }
        [[ "$hostname" =~ ^[A-Za-z0-9-]+$ ]] || { log_err "hostname 无效：$hostname"; return 1; }
        [[ "$role" == 'PRIMARY' || "$role" == 'SECONDARY' ]] || { log_err "节点角色无效：$role"; return 1; }
        [[ -z "${seen_ips[$ip]+x}" ]] || { log_err "节点 IP 重复：$ip"; return 1; }
        [[ -z "${seen_names[$hostname]+x}" ]] || { log_err "节点 hostname 重复：$hostname"; return 1; }
        seen_ips[$ip]=1
        seen_names[$hostname]=1
        [[ "$role" == 'PRIMARY' ]] && primary_count=$((primary_count + 1)) || secondary_count=$((secondary_count + 1))
        BM_NODE_IPS+=("$ip")
        BM_NODE_NAMES+=("$hostname")
        BM_NODE_ROLES+=("$role")
    done < "$NODES_FILE"
    [[ ${#BM_NODE_IPS[@]} -ge 2 ]] || { log_err '裸机 AG 至少需要两台节点。'; return 1; }
    [[ $primary_count -eq 1 && $secondary_count -ge 1 ]] || { log_err '节点清单必须恰有一个 PRIMARY，并至少有一个 SECONDARY。'; return 1; }
}

primary_ip() {
    local idx
    for idx in "${!BM_NODE_ROLES[@]}"; do
        if [[ "${BM_NODE_ROLES[$idx]}" == 'PRIMARY' ]]; then
            printf '%s' "${BM_NODE_IPS[$idx]}"
            return 0
        fi
    done
    return 1
}