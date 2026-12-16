#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    printf '%s\n' '[ERROR] 请使用 sudo 运行 Docker SQL Server 运维菜单。' >&2
    exit 1
fi

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
validate_docker_config || exit 1
LOG_AG_NAME="${LOG_AG_NAME:-LogAG}"
LOG_AG_SYNC_MODE="${LOG_AG_SYNC_MODE:-ASYNCHRONOUS_COMMIT}"
sql_ident "$LOG_AG_NAME" >/dev/null || exit 1
init_logging menu
mkdir -p -m 700 "$STATE_DIR" "$STATE_DIR/tmp" "$LOG_DIR_LOCAL"
exec 9>"$STATE_DIR/cluster.lock"
chmod 600 "$STATE_DIR/cluster.lock"
flock -n 9 || { log_err '另一个 Docker 安装/运维会话正在执行；为避免并发变更已退出。'; exit 1; }
DK_RUN_TMP=$(mktemp -d "$STATE_DIR/tmp/run.XXXXXX")
chmod 700 "$DK_RUN_TMP"
cleanup_menu() {
    unset SA_PASS CERT_PASSWORD AG_LOGIN_PASSWORD NEW_USER_PASSWORD
    [[ -z "${DK_SA_HANDOFF_FILE:-}" ]] || rm -f -- "$DK_SA_HANDOFF_FILE"
    case "${DK_RUN_TMP:-}" in
        "$STATE_DIR"/tmp/run.*) rm -rf -- "$DK_RUN_TMP" ;;
    esac
}
trap cleanup_menu EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

AG_CERT_NAME='ag_certificate_docker'
AG_LOGIN_NAME='ag_login_docker'
AG_ENDPOINT_NAME='AG_endpoint'
# 宿主机 $VAR_OPT_MSSQL_DIR 映射到容器 /var/opt/mssql，证书目录一一对应
AG_CERT_HOST_DIR="$CERTS_DIR"
AG_CERT_CONTAINER_DIR='/var/opt/mssql/certs'
AG_SECRET_FILE="$STATE_DIR/ag_secrets.env"

SELECTED_DATABASES=()
TARGET_AG_INDICES=()
ACTIVE_AG_NAME=$AG_NAME
ACTIVE_AG_DEFAULT_MODE=$AG_SYNC_MODE
CHOSEN_SYNC_MODE=$AG_SYNC_MODE
CHOSEN_PERMS=''

load_sa_credentials() {
    local handoff=${DK_SA_HANDOFF_FILE:-}
    unset DK_SA_HANDOFF_FILE
    if [[ -n "$handoff" && -f "$handoff" && ! -L "$handoff" \
        && $(stat -c '%a' "$handoff") == 600 \
        && $(stat -c '%u' "$handoff") == 0 ]]; then
        source "$handoff"
        rm -f -- "$handoff"
    fi
    [[ -n "${SA_PASS:-}" ]] || prompt_sa_password
}

save_ag_secrets() {
    local cert_password=$1 login_password=$2 cert_name=${3:-$AG_CERT_NAME}
    (
        umask 077
        {
            printf 'SAVED_AG_NAME=%q\n' "$AG_NAME"
            printf 'SAVED_AG_CERT_NAME=%q\n' "$cert_name"
            printf 'CERT_PASSWORD=%q\n' "$cert_password"
            printf 'AG_LOGIN_PASSWORD=%q\n' "$login_password"
        } > "$AG_SECRET_FILE"
    )
    chmod 600 "$AG_SECRET_FILE"
}

get_ag_secrets() {
    local cert_password login_password
    if [[ -s "$AG_SECRET_FILE" ]]; then
        [[ -f "$AG_SECRET_FILE" && ! -L "$AG_SECRET_FILE" && $(stat -c '%a' "$AG_SECRET_FILE") == 600 && $(stat -c '%u' "$AG_SECRET_FILE") == 0 ]] || { log_err "$AG_SECRET_FILE 权限必须为 600。"; return 1; }
        source "$AG_SECRET_FILE"
        [[ "${SAVED_AG_NAME:-}" == "$AG_NAME" ]] || { log_err '本地 AG 密钥文件中的 AG 名与 config.sh 不一致。'; return 1; }
        [[ -n "${SAVED_AG_CERT_NAME:-}" ]] && AG_CERT_NAME=$SAVED_AG_CERT_NAME
        if password_policy_ok "${CERT_PASSWORD:-}" && password_policy_ok "${AG_LOGIN_PASSWORD:-}"; then
            return 0
        fi
        log_warn '检测到旧版 AG 密钥密码不满足 SQL Server 复杂度策略，正在自动重新生成...'
    fi

    command -v openssl >/dev/null 2>&1 || { log_err '缺少 openssl。'; return 1; }
    cert_password="Ag!9_$(openssl rand -hex 24)Zz#"
    login_password="Lg!9_$(openssl rand -hex 24)Zz#"
    save_ag_secrets "$cert_password" "$login_password" "$AG_CERT_NAME"
    source "$AG_SECRET_FILE"
    unset cert_password login_password
}

ag_exists_named() {
    local server=$1 group_name=${2:-$AG_NAME} result
    result=$(sql_query "$server" master \
        "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = $(sql_literal "$group_name")) THEN 1 ELSE 0 END;") || return 1
    [[ "${result//[[:space:]]/}" == 1 ]]
}

ag_exists() { ag_exists_named "$1" "$AG_NAME"; }

ag_exists_anywhere() {
    local group_name=${1:-$AG_NAME} host
    for host in "${DK_NODE_IPS[@]}"; do
        ag_exists_named "$host" "$group_name" 2>/dev/null && return 0
    done
    return 1
}

resolve_ag_primary_ip() {
    local group_name=${1:-$AG_NAME} host result any_ag=0 configured idx main_primary
    for host in "${DK_NODE_IPS[@]}"; do
        result=$(sql_query "$host" master \
            "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups AS ag JOIN sys.availability_replicas AS ar ON ar.group_id=ag.group_id JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id=ar.replica_id WHERE ag.name=$(sql_literal "$group_name") AND ars.is_local=1 AND ars.role_desc='PRIMARY') THEN 1 ELSE 0 END;") || continue
        [[ "${result//[[:space:]]/}" == 1 ]] && { printf '%s' "$host"; return 0; }
        result=$(sql_query "$host" master \
            "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups WHERE name=$(sql_literal "$group_name")) THEN 1 ELSE 0 END;") || continue
        [[ "${result//[[:space:]]/}" == 1 ]] && any_ag=1
    done
    ((any_ag)) && { log_err "AG [$group_name] 存在，但未能定位在线主副本；停止写操作。"; return 1; }
    if [[ "$group_name" == "$LOG_AG_NAME" ]]; then
        main_primary=$(primary_ip) || return 1
        for idx in "${!DK_NODE_IPS[@]}"; do
            [[ "${DK_NODE_IPS[$idx]}" != "$main_primary" ]] && { printf '%s' "${DK_NODE_IPS[$idx]}"; return 0; }
        done
        log_err "无法为 $LOG_AG_NAME 定位主节点（需要至少 2 台节点）。"
        return 1
    fi
    configured=$(primary_ip) || return 1
    printf '%s' "$configured"
}

current_ag_primary_ip() { resolve_ag_primary_ip "$AG_NAME"; }

ag_member_indices() {
    local group_name=${1:-$AG_NAME} idx main_primary
    TARGET_AG_INDICES=()
    if [[ "$group_name" == "$LOG_AG_NAME" ]]; then
        main_primary=$(primary_ip) || return 1
        for idx in "${!DK_NODE_IPS[@]}"; do
            [[ "${DK_NODE_IPS[$idx]}" == "$main_primary" ]] && continue
            TARGET_AG_INDICES+=("$idx")
        done
        ((${#TARGET_AG_INDICES[@]} >= 2)) || { log_err "AG [$LOG_AG_NAME]（方案一：mssql-2 主 -> mssql-3 异步从）至少需要 3 台节点；请先执行 [13] 登记并部署第 3 节点。"; return 1; }
    else
        for idx in "${!DK_NODE_IPS[@]}"; do TARGET_AG_INDICES+=("$idx"); done
        ((${#TARGET_AG_INDICES[@]} >= 2)) || { log_err "AG [$group_name] 至少需要 2 台节点。"; return 1; }
    fi
}

select_target_ag() {
    local action_label=$1 choice
    if ((${#DK_NODE_IPS[@]} < 3)) && ! ag_exists_anywhere "$LOG_AG_NAME"; then
        ACTIVE_AG_NAME=$AG_NAME; ACTIVE_AG_DEFAULT_MODE=$AG_SYNC_MODE; return 0
    fi
    printf '\n请选择要【%s】的 AG 组：\n' "$action_label"
    printf '  [1] %-12s (核心库: %s)\n' "$AG_NAME" "${AG_DBS[*]}"
    printf '  [2] %-12s (日志库: %s | 方案一: mssql-2 主 -> mssql-3 异步从)\n' "$LOG_AG_NAME" "${LOG_AG_DBS[*]}"
    printf '  [0] 取消返回\n'
    read -r -p '选择 AG 编号 [1/2] (默认 1): ' choice
    case "${choice:-1}" in
        1) ACTIVE_AG_NAME=$AG_NAME; ACTIVE_AG_DEFAULT_MODE=$AG_SYNC_MODE; return 0 ;;
        2) ACTIVE_AG_NAME=$LOG_AG_NAME; ACTIVE_AG_DEFAULT_MODE=$LOG_AG_SYNC_MODE; return 0 ;;
        0) return 1 ;;
        *) log_err 'AG 编号无效。'; return 1 ;;
    esac
}

choose_replica_sync_mode() {
    local rep_name=$1 group_name=$2 default_mode=$3 default_num choice
    [[ "$default_mode" == 'ASYNCHRONOUS_COMMIT' ]] && default_num=2 || default_num=1
    printf '\n为副本 %s (AG: %s) 选择可用性模式：\n' "$rep_name" "$group_name"
    printf '  [1] SYNCHRONOUS_COMMIT  （同步提交：零数据丢失，用于同机房高可用）\n'
    printf '  [2] ASYNCHRONOUS_COMMIT （异步提交：不阻塞主库写入，用于只读/容灾/日志库）\n'
    while true; do
        read -r -p "请选择 [1/2] (默认 $default_num): " choice
        case "${choice:-$default_num}" in
            1) CHOSEN_SYNC_MODE='SYNCHRONOUS_COMMIT'; return 0 ;;
            2) CHOSEN_SYNC_MODE='ASYNCHRONOUS_COMMIT'; return 0 ;;
            *) log_warn '无效输入，请输入 1 或 2。' ;;
        esac
    done
}

format_sql_table() {
    awk -F'|' 'NR==2{for(i=1;i<=NF;i++) gsub(/-+/,"----------",$i)}{print}' OFS='|' | column -t -s '|'
}

verify_ag() {
    local server=$1 filter_ag=${2:-} where_rep='' where_db='' replica_out db_out
    if [[ -n "$filter_ag" ]]; then
        where_rep="WHERE ag.name = $(sql_literal "$filter_ag")"
        where_db="AND ag.name = $(sql_literal "$filter_ag")"
    fi

    replica_out=$(sql_query_table "$server" master "SET NOCOUNT ON;
SELECT ag.name AS AGName, ar.replica_server_name AS Replica, ISNULL(ars.role_desc, '-') AS Role,
       CASE ar.availability_mode_desc WHEN 'SYNCHRONOUS_COMMIT' THEN 'SYNC' WHEN 'ASYNCHRONOUS_COMMIT' THEN 'ASYNC' ELSE ISNULL(ar.availability_mode_desc, '-') END AS SyncMode,
       ISNULL(ars.connected_state_desc, '-') AS ConnState, ISNULL(ars.synchronization_health_desc, '-') AS SyncHealth
FROM sys.availability_groups AS ag
JOIN sys.availability_replicas AS ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
$where_rep ORDER BY ag.name, ar.replica_server_name;") || return 1

    db_out=$(sql_query_table "$server" master "SET NOCOUNT ON;
SELECT ag.name AS AGName, d.name AS DatabaseName,
       ISNULL(drs.synchronization_state_desc, '-') AS SyncState, ISNULL(drs.synchronization_health_desc, '-') AS SyncHealth
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.databases AS d ON d.database_id = drs.database_id
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id
WHERE drs.is_local = 1 $where_db ORDER BY ag.name, d.name;") || return 1

    if [[ $(printf '%s\n' "$replica_out" | wc -l) -gt 2 ]]; then
        printf '%s\n' "$replica_out" | format_sql_table
    else
        printf '(当前节点暂无 AG 信息)\n'
    fi
    printf '\n'
    if [[ $(printf '%s\n' "$db_out" | wc -l) -gt 2 ]]; then
        printf '%s\n' "$db_out" | format_sql_table
    else
        printf '(当前暂无已加入 AG 的数据库)\n'
    fi
}

create_ag() {
    local auto_mode=${1:-}
    local group_name default_mode primary primary_name cert_password_literal login_password_literal ag_identifier
    local secondary_sql sql_file cert_file key_file host name idx rep_mode sync_sec_cnt sec_order=0 just_added_replica=0
    local replica_clause='' endpoint_addr=''

    if [[ "$auto_mode" == 'auto' ]]; then
        ACTIVE_AG_NAME=$AG_NAME; ACTIVE_AG_DEFAULT_MODE=$AG_SYNC_MODE
    else
        select_target_ag '创建/续跑或添加副本' || return 0
    fi
    group_name=$ACTIVE_AG_NAME
    default_mode=$ACTIVE_AG_DEFAULT_MODE

    ag_member_indices "$group_name" || return 1
    primary=$(resolve_ag_primary_ip "$group_name") || { log_err "无法确定 AG [$group_name] 主节点。"; return 1; }
    primary_name=''
    for idx in "${TARGET_AG_INDICES[@]}"; do
        [[ "${DK_NODE_IPS[$idx]}" == "$primary" ]] && { primary_name=${DK_NODE_NAMES[$idx]}; break; }
    done
    [[ -n "$primary_name" ]] || { log_err "找不到 AG [$group_name] 主节点 hostname。"; return 1; }
    ag_identifier=$(sql_ident "$group_name") || return 1
    get_ag_secrets || return 1

    if ! ag_exists_named "$primary" "$group_name"; then
        for idx in "${TARGET_AG_INDICES[@]}"; do
            [[ "${DK_NODE_IPS[$idx]}" == "$primary" ]] && continue
            host=${DK_NODE_IPS[$idx]}
            name=${DK_NODE_NAMES[$idx]}
            sec_order=$((sec_order + 1))
            if [[ "$auto_mode" == 'auto' ]]; then
                rep_mode=$default_mode
            elif [[ "$group_name" == "$LOG_AG_NAME" ]]; then
                choose_replica_sync_mode "$name" "$group_name" 'ASYNCHRONOUS_COMMIT' || return 1
                rep_mode=$CHOSEN_SYNC_MODE
            elif ((sec_order == 1)); then
                rep_mode=$default_mode
            else
                choose_replica_sync_mode "$name" "$group_name" 'ASYNCHRONOUS_COMMIT' || return 1
                rep_mode=$CHOSEN_SYNC_MODE
            fi
            endpoint_addr=$name
            if ! ssh_run "$primary" "docker exec '$DOCKER_CONTAINER_NAME' getent hosts '$name' >/dev/null 2>&1"; then
                log_warn "主节点容器暂无法解析主机名 $name，自动使用内网 IP ($host) 作为 ENDPOINT_URL。"
                endpoint_addr=$host
            fi
            [[ -n "$replica_clause" ]] && replica_clause+=","$'\n'
            replica_clause+="N'$name' WITH (ENDPOINT_URL=N'tcp://$endpoint_addr:$HADR_PORT', AVAILABILITY_MODE=$rep_mode, FAILOVER_MODE=MANUAL, SEEDING_MODE=AUTOMATIC, SECONDARY_ROLE(ALLOW_CONNECTIONS=ALL))"
        done
        [[ -n "$replica_clause" ]] || { log_err "AG [$group_name] 至少需要一个从节点。"; return 1; }
        if [[ "$auto_mode" != 'auto' ]]; then
            confirm_exact "CREATE-$group_name" "主副本 $primary_name ($primary) 创建 AG [$group_name]，主模式 $default_mode" || return 0
        else
            log_info "自动模式：将在 $primary_name ($primary) 创建 AG [$group_name]。"
        fi
    else
        log_warn "检测到 AG [$group_name] 已存在，将执行副本补全/续跑检查。"
    fi

    cert_password_literal=$(sql_literal "$CERT_PASSWORD")
    login_password_literal=$(sql_literal "$AG_LOGIN_PASSWORD")
    sql_file=$(mktemp "$DK_RUN_TMP/create-ag.XXXXXX")
    chmod 600 "$sql_file"
    cat > "$sql_file" <<SQL
SET NOCOUNT ON;
USE [master];
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = $cert_password_literal;
IF SUSER_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE LOGIN [$AG_LOGIN_NAME] WITH PASSWORD = $login_password_literal, CHECK_POLICY = OFF;
IF DATABASE_PRINCIPAL_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE USER [$AG_LOGIN_NAME] FOR LOGIN [$AG_LOGIN_NAME];
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'$AG_CERT_NAME')
    CREATE CERTIFICATE [$AG_CERT_NAME] AUTHORIZATION [$AG_LOGIN_NAME] WITH SUBJECT = N'$AG_NAME HADR certificate', EXPIRY_DATE = '20991231';
ELSE
    ALTER AUTHORIZATION ON CERTIFICATE::[$AG_CERT_NAME] TO [$AG_LOGIN_NAME];
IF NOT EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'$AG_ENDPOINT_NAME')
    CREATE ENDPOINT [$AG_ENDPOINT_NAME]
    STATE = STARTED AS TCP (LISTENER_PORT = $HADR_PORT, LISTENER_IP = ALL)
    FOR DATA_MIRRORING (ROLE = ALL, AUTHENTICATION = CERTIFICATE [$AG_CERT_NAME], ENCRYPTION = REQUIRED ALGORITHM AES);
IF EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'$AG_ENDPOINT_NAME')
   AND NOT EXISTS (
       SELECT 1 FROM sys.database_mirroring_endpoints AS dme
       JOIN sys.certificates AS c ON c.certificate_id = dme.certificate_id
       WHERE dme.endpoint_id = (SELECT endpoint_id FROM sys.endpoints WHERE name = N'$AG_ENDPOINT_NAME')
         AND c.name = N'$AG_CERT_NAME'
   )
    THROW 51000, 'Existing HADR endpoint uses another certificate; refusing to alter it.', 1;
GRANT CONNECT ON ENDPOINT::[$AG_ENDPOINT_NAME] TO [$AG_LOGIN_NAME];
BACKUP CERTIFICATE [$AG_CERT_NAME]
TO FILE = N'$AG_CERT_CONTAINER_DIR/$AG_CERT_NAME.cert'
WITH PRIVATE KEY (FILE = N'$AG_CERT_CONTAINER_DIR/$AG_CERT_NAME.key', ENCRYPTION BY PASSWORD = $cert_password_literal);
SQL

    for idx in "${TARGET_AG_INDICES[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        ssh_run "$host" "install -d -o '$MSSQL_UID' -g '$MSSQL_GID' -m 0750 '$AG_CERT_HOST_DIR' && rm -f -- '$AG_CERT_HOST_DIR/$AG_CERT_NAME.cert' '$AG_CERT_HOST_DIR/$AG_CERT_NAME.key'" || { rm -f -- "$sql_file"; return 1; }
    done
    sql_run_file "$primary" "$sql_file" || { rm -f -- "$sql_file"; return 1; }
    rm -f -- "$sql_file"

    if ! ag_exists_named "$primary" "$group_name"; then
        sql_file=$(mktemp "$DK_RUN_TMP/create-ag-group.XXXXXX")
        chmod 600 "$sql_file"
        cat > "$sql_file" <<SQL
SET NOCOUNT ON;
USE [master];
CREATE AVAILABILITY GROUP $ag_identifier WITH (CLUSTER_TYPE = NONE) FOR REPLICA ON
N'$primary_name' WITH (ENDPOINT_URL=N'tcp://$primary_name:$HADR_PORT', AVAILABILITY_MODE=$default_mode, FAILOVER_MODE=MANUAL, SEEDING_MODE=AUTOMATIC, PRIMARY_ROLE(ALLOW_CONNECTIONS=ALL)),
$replica_clause;
SQL
        sql_run_file "$primary" "$sql_file" || { rm -f -- "$sql_file"; return 1; }
        rm -f -- "$sql_file"
    fi

    cert_file=$(mktemp "$DK_RUN_TMP/$AG_CERT_NAME.XXXXXX.cert")
    key_file=$(mktemp "$DK_RUN_TMP/$AG_CERT_NAME.XXXXXX.key")
    chmod 600 "$cert_file" "$key_file"
    scp_from "$primary" "$AG_CERT_HOST_DIR/$AG_CERT_NAME.cert" "$cert_file" || { rm -f -- "$cert_file" "$key_file"; return 1; }
    scp_from "$primary" "$AG_CERT_HOST_DIR/$AG_CERT_NAME.key" "$key_file" || { rm -f -- "$cert_file" "$key_file"; return 1; }

    for idx in "${TARGET_AG_INDICES[@]}"; do
        [[ "${DK_NODE_IPS[$idx]}" == "$primary" ]] && continue
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        just_added_replica=0

        if ! sql_query "$primary" master \
            "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_replicas WHERE group_id = (SELECT group_id FROM sys.availability_groups WHERE name=$(sql_literal "$group_name")) AND replica_server_name=$(sql_literal "$name")) THEN 1 ELSE 0 END;" \
            | grep -q '^1$'; then
            if [[ "$auto_mode" == 'auto' ]]; then
                rep_mode=$default_mode
            else
                sync_sec_cnt=$(sql_query "$primary" master \
                    "SET NOCOUNT ON; SELECT COUNT(1) FROM sys.availability_replicas AS ar JOIN sys.availability_groups AS ag ON ag.group_id=ar.group_id WHERE ag.name=$(sql_literal "$group_name") AND ar.replica_server_name<>$(sql_literal "$primary_name") AND ar.availability_mode_desc='SYNCHRONOUS_COMMIT';" 2>/dev/null || echo 0)
                sync_sec_cnt=${sync_sec_cnt//[[:space:]]/}
                if [[ "$group_name" == "$LOG_AG_NAME" ]] || ((sync_sec_cnt >= 1)); then
                    choose_replica_sync_mode "$name" "$group_name" 'ASYNCHRONOUS_COMMIT' || { rm -f -- "$cert_file" "$key_file"; return 1; }
                else
                    choose_replica_sync_mode "$name" "$group_name" "$default_mode" || { rm -f -- "$cert_file" "$key_file"; return 1; }
                fi
                rep_mode=$CHOSEN_SYNC_MODE
                confirm_exact "ADD-REPLICA-$name" "将新副本 $name 加入 AG [$group_name]，模式 $rep_mode" || { rm -f -- "$cert_file" "$key_file"; return 0; }
            fi

            endpoint_addr=$name
            if ! ssh_run "$primary" "docker exec '$DOCKER_CONTAINER_NAME' getent hosts '$name' >/dev/null 2>&1"; then
                log_warn "主节点容器暂无法解析主机名 $name，自动使用内网 IP ($host) 作为 ENDPOINT_URL。"
                endpoint_addr=$host
            fi
            sql_run_text "$primary" "ALTER AVAILABILITY GROUP $ag_identifier ADD REPLICA ON N'$name' WITH (ENDPOINT_URL=N'tcp://$endpoint_addr:$HADR_PORT', AVAILABILITY_MODE=$rep_mode, FAILOVER_MODE=MANUAL, SEEDING_MODE=AUTOMATIC, SECONDARY_ROLE(ALLOW_CONNECTIONS=ALL));" || { rm -f -- "$cert_file" "$key_file"; return 1; }
            just_added_replica=1
        fi

        scp_to "$host" "$cert_file" "$AG_CERT_HOST_DIR/$AG_CERT_NAME.cert" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        scp_to "$host" "$key_file" "$AG_CERT_HOST_DIR/$AG_CERT_NAME.key" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        ssh_run "$host" "chown '${MSSQL_UID}:${MSSQL_GID}' '$AG_CERT_HOST_DIR/$AG_CERT_NAME.cert' '$AG_CERT_HOST_DIR/$AG_CERT_NAME.key' && chmod 600 '$AG_CERT_HOST_DIR/$AG_CERT_NAME.cert' '$AG_CERT_HOST_DIR/$AG_CERT_NAME.key'" || { rm -f -- "$cert_file" "$key_file"; return 1; }

        secondary_sql=$(cat <<SQL
SET NOCOUNT ON;
USE [master];
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = $cert_password_literal;
IF SUSER_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE LOGIN [$AG_LOGIN_NAME] WITH PASSWORD = $login_password_literal, CHECK_POLICY = OFF;
IF DATABASE_PRINCIPAL_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE USER [$AG_LOGIN_NAME] FOR LOGIN [$AG_LOGIN_NAME];
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'$AG_CERT_NAME')
    CREATE CERTIFICATE [$AG_CERT_NAME] AUTHORIZATION [$AG_LOGIN_NAME]
    FROM FILE = N'$AG_CERT_CONTAINER_DIR/$AG_CERT_NAME.cert'
    WITH PRIVATE KEY (FILE = N'$AG_CERT_CONTAINER_DIR/$AG_CERT_NAME.key', DECRYPTION BY PASSWORD = $cert_password_literal);
ELSE
    ALTER AUTHORIZATION ON CERTIFICATE::[$AG_CERT_NAME] TO [$AG_LOGIN_NAME];
IF NOT EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'$AG_ENDPOINT_NAME')
    CREATE ENDPOINT [$AG_ENDPOINT_NAME]
    STATE = STARTED AS TCP (LISTENER_PORT = $HADR_PORT, LISTENER_IP = ALL)
    FOR DATA_MIRRORING (ROLE = ALL, AUTHENTICATION = CERTIFICATE [$AG_CERT_NAME], ENCRYPTION = REQUIRED ALGORITHM AES);
IF EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'$AG_ENDPOINT_NAME')
   AND NOT EXISTS (
       SELECT 1 FROM sys.database_mirroring_endpoints AS dme
       JOIN sys.certificates AS c ON c.certificate_id = dme.certificate_id
       WHERE dme.endpoint_id = (SELECT endpoint_id FROM sys.endpoints WHERE name = N'$AG_ENDPOINT_NAME')
         AND c.name = N'$AG_CERT_NAME'
   )
    THROW 51000, 'Existing HADR endpoint uses another certificate; refusing to alter it.', 1;
GRANT CONNECT ON ENDPOINT::[$AG_ENDPOINT_NAME] TO [$AG_LOGIN_NAME];
SQL
)
        sql_run_text "$host" "$secondary_sql" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        if ((just_added_replica == 1)) && ag_exists_named "$host" "$group_name" 2>/dev/null; then
            log_warn "检测到从节点 $name ($host) 存在残留的孤儿 AG [$group_name]，正在自动清理后重新加入..."
            sql_run_text "$host" "DROP AVAILABILITY GROUP $ag_identifier;" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        fi
        if ! sql_query "$host" master "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups WHERE name=$(sql_literal "$group_name")) THEN 1 ELSE 0 END;" | grep -q '^1$'; then
            sql_run_text "$host" "ALTER AVAILABILITY GROUP $ag_identifier JOIN WITH (CLUSTER_TYPE = NONE); ALTER AVAILABILITY GROUP $ag_identifier GRANT CREATE ANY DATABASE;" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        fi
        log_info "$name 已加入 AG [$group_name]。"
    done

    rm -f -- "$cert_file" "$key_file"
    sleep 2
    verify_ag "$primary" "$group_name"
}

modify_replica_sync_mode() {
    local group_name primary raw_lines rep_name rep_mode rep_role choice idx target_mode
    local -a rep_names=() rep_modes=() rep_roles=()
    select_target_ag '修改副本同步模式' || return 0
    group_name=$ACTIVE_AG_NAME
    primary=$(resolve_ag_primary_ip "$group_name") || return 1
    ag_exists_named "$primary" "$group_name" || { log_err "AG [$group_name] 尚未创建。"; return 1; }

    raw_lines=$(sql_query "$primary" master "SET NOCOUNT ON;
SELECT ar.replica_server_name + N'|' + ar.availability_mode_desc + N'|' + ISNULL(ars.role_desc, N'-')
FROM sys.availability_replicas AS ar
JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
WHERE ag.name = $(sql_literal "$group_name")
ORDER BY ar.replica_server_name;") || return 1

    printf '\nAG [%s] 当前副本同步模式：\n' "$group_name"
    idx=1
    while IFS='|' read -r rep_name rep_mode rep_role; do
        rep_name=${rep_name//[[:space:]]/}; rep_mode=${rep_mode//[[:space:]]/}; rep_role=${rep_role//[[:space:]]/}
        [[ -z "$rep_name" ]] && continue
        rep_names+=("$rep_name"); rep_modes+=("$rep_mode"); rep_roles+=("$rep_role")
        printf '  [%d] %-12s (角色: %-10s | 当前模式: %s)\n' "$idx" "$rep_name" "$rep_role" "$rep_mode"
        idx=$((idx + 1))
    done <<< "$raw_lines"

    ((${#rep_names[@]} > 0)) || { log_err "未找到 AG [$group_name] 的副本信息。"; return 1; }
    read -r -p '选择要修改同步模式的副本编号 (输入 0 取消): ' choice
    [[ "$choice" == 0 ]] && return 0
    [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#rep_names[@]})) || { log_err '编号无效。'; return 1; }

    idx=$((choice - 1))
    rep_name=${rep_names[$idx]}; rep_mode=${rep_modes[$idx]}
    if [[ "$rep_mode" == 'SYNCHRONOUS_COMMIT' ]]; then
        choose_replica_sync_mode "$rep_name" "$group_name" 'ASYNCHRONOUS_COMMIT' || return 1
    else
        choose_replica_sync_mode "$rep_name" "$group_name" 'SYNCHRONOUS_COMMIT' || return 1
    fi
    target_mode=$CHOSEN_SYNC_MODE
    [[ "$target_mode" == "$rep_mode" ]] && { log_info "副本 $rep_name 当前已是 $target_mode，无需修改。"; return 0; }

    confirm_exact "MODE-$rep_name" "确认将 AG [$group_name] 副本 $rep_name 从 $rep_mode 修改为 $target_mode" || return 0
    sql_run_text "$primary" "ALTER AVAILABILITY GROUP $(sql_ident "$group_name") MODIFY REPLICA ON $(sql_literal "$rep_name") WITH (AVAILABILITY_MODE = $target_mode);" || return 1
    log_info "副本 $rep_name 同步模式已切换为 $target_mode。"
    sleep 2
    verify_ag "$primary" "$group_name"
}

is_ag_database_configured() {
    local wanted=$1 db
    for db in "${AG_DBS[@]}"; do [[ "$db" == "$wanted" ]] && return 0; done
    return 1
}

is_log_ag_database_configured() {
    local wanted=$1 db
    for db in "${LOG_AG_DBS[@]}"; do [[ "$db" == "$wanted" ]] && return 0; done
    return 1
}

list_local_backups() {
    find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.bak' -printf '%f\n' 2>/dev/null | sort || true
}

list_remote_backups() {
    local host=$1
    ssh_run "$host" "find '$BACKUP_DIR' -maxdepth 1 -type f -name '*.bak' -printf '%f\n' 2>/dev/null | sort" 2>/dev/null || true
}

check_local_backup_readable() {
    local bak=$1
    [[ -f "$BACKUP_DIR/$bak" && -r "$BACKUP_DIR/$bak" ]]
}

check_remote_backup_readable() {
    local host=$1 bak=$2 rc
    rc=$(ssh_run "$host" "f='$BACKUP_DIR/$bak'; if [ ! -f \"\$f\" ]; then echo 1; else chown '${MSSQL_UID}:${MSSQL_GID}' \"\$f\" 2>/dev/null || chmod a+r \"\$f\" 2>/dev/null || true; if docker exec '$DOCKER_CONTAINER_NAME' test -r \"\$f\" 2>/dev/null; then echo 0; else echo 2; fi; fi" 2>/dev/null || echo 3)
    rc=${rc//[[:space:]]/}
    case "$rc" in 0) return 0 ;; 1) return 1 ;; 2) return 2 ;; *) return 3 ;; esac
}

sync_backup_to_target() {
    local host=$1 bak=$2
    local local_file="$BACKUP_DIR/$bak" remote_tmp="$BACKUP_DIR/.${bak}.tmp.$$" remote_final="$BACKUP_DIR/$bak"
    check_local_backup_readable "$bak" || { log_err "当前服务器找不到备份文件：$local_file"; return 1; }
    log_info "目标节点 $host 缺失 $bak，正在从当前服务器 $local_file 自动传输..."
    ssh_run "$host" "install -d -o '$MSSQL_UID' -g '$MSSQL_GID' -m 0750 '$BACKUP_DIR'" || { log_err "无法在目标节点 $host 创建目录 $BACKUP_DIR"; return 1; }

    if command -v rsync >/dev/null 2>&1 && ssh_run "$host" 'command -v rsync >/dev/null 2>&1'; then
        if ! rsync -aP -e "ssh -p $SSH_PORT -i $SSH_KEY -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10" \
            "$local_file" "$SSH_USER@$host:$remote_tmp"; then
            ssh_run "$host" "rm -f -- '$remote_tmp'" 2>/dev/null || true
            log_err "rsync 传输 $bak 到 $host 失败。"
            return 1
        fi
    else
        if ! scp_to "$host" "$local_file" "$remote_tmp"; then
            ssh_run "$host" "rm -f -- '$remote_tmp'" 2>/dev/null || true
            log_err "scp 传输 $bak 到 $host 失败。"
            return 1
        fi
    fi

    ssh_run "$host" "mv -f -- '$remote_tmp' '$remote_final' && chown '${MSSQL_UID}:${MSSQL_GID}' '$remote_final' && chmod 640 '$remote_final'" || {
        ssh_run "$host" "rm -f -- '$remote_tmp'" 2>/dev/null || true
        log_err "目标节点 $host 完成备份文件落盘授权失败。"
        return 1
    }
    check_remote_backup_readable "$host" "$bak" || { log_err "传输完成后容器仍无法读取 $host:$remote_final"; return 1; }
    log_info "[OK] 已将 $bak 成功传输并授权至 $host:$remote_final"
}

select_databases() {
    local action_name=$1 mode=${2:-all} p_host=${3:-} s_host=${4:-}
    local idx=1 entry database bak c_data c_log role_hint path_hint bak_state
    local user_choices normalized lower choice p_baks='' s_baks='' l_baks='' node_baks=''
    local -a pool=()
    local -A picked=()

    for entry in "${DATABASES[@]}"; do
        entry=${entry//$'\r'/}
        IFS='|' read -r database bak c_data c_log <<< "$entry"
        [[ "$mode" == 'ag_only' ]] && ! is_ag_database_configured "$database" && continue
        [[ "$mode" == 'log_ag_only' ]] && ! is_log_ag_database_configured "$database" && continue
        pool+=("$entry")
    done
    ((${#pool[@]} > 0)) || { log_err 'config.sh 中未找到可选数据库。'; return 1; }

    if [[ "$mode" == 'restore' ]]; then
        printf '\n==========================================================\n'
        printf '[提示] 还原数据库前，请将对应的 .bak 备份文件放到当前服务器目录：\n'
        printf '       %s\n' "$BACKUP_DIR"
        printf '       （目标节点不存在时，脚本会自动从当前服务器传输至目标节点）\n'
        printf '==========================================================\n'
        l_baks=$(list_local_backups)
        [[ -n "$p_host" ]] && p_baks=$(list_remote_backups "$p_host")
        [[ -n "$s_host" ]] && s_baks=$(list_remote_backups "$s_host")
    fi

    printf '\n==========================================================\n'
    printf '请选择需要【%s】的数据库 (支持单选、逗号多选如 1,3,5，或输入 0/all 全选):\n' "$action_name"
    printf '  [0] ALL (全部%s)\n' "$action_name"
    for entry in "${pool[@]}"; do
        IFS='|' read -r database bak c_data c_log <<< "$entry"
        if is_ag_database_configured "$database"; then
            role_hint="$AG_NAME -> 主节点"
            path_hint="${c_data:-$DATA_DIR}"
            node_baks=$p_baks
        else
            role_hint="$LOG_AG_NAME/日志 -> mssql-2"
            path_hint="${c_data:-$DATA_DIR}"
            [[ -n "$s_host" ]] && node_baks=$s_baks || node_baks=$p_baks
        fi
        if [[ "$mode" == 'restore' ]]; then
            if [[ -n "$node_baks" ]] && printf '%s\n' "$node_baks" | grep -Fxq -- "$bak"; then
                bak_state='[目标已就绪]'
            elif [[ -n "$l_baks" ]] && printf '%s\n' "$l_baks" | grep -Fxq -- "$bak"; then
                bak_state='[本机可自动传输]'
            else
                bak_state='[未找到]'
            fi
            printf '  [%d] %-12s (%-22s | 备份:%-15s %-14s | 目录:%s)\n' "$idx" "$database" "$role_hint" "$bak" "$bak_state" "$path_hint"
        else
            printf '  [%d] %-12s (%-22s | 备份:%s | 目录:%s)\n' "$idx" "$database" "$role_hint" "$bak" "$path_hint"
        fi
        idx=$((idx + 1))
    done
    printf '==========================================================\n'
    read -r -p '请输入选项 (例如 1,3,5 或 0/all，直接回车取消): ' user_choices
    [[ -n "${user_choices//[[:space:]]/}" ]] || { log_warn '已取消选择。'; return 1; }

    SELECTED_DATABASES=()
    normalized=${user_choices//,/ }
    lower=${normalized,,}
    if [[ " $lower " == *" 0 "* || " $lower " == *" all "* ]]; then
        SELECTED_DATABASES=("${pool[@]}")
        log_info "已选择：${action_name}全部数据库 (${#SELECTED_DATABASES[@]} 个)"
        return 0
    fi
    for choice in $normalized; do
        if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#pool[@]})); then
            if [[ -z "${picked[$choice]+x}" ]]; then
                picked[$choice]=1
                SELECTED_DATABASES+=("${pool[$((choice - 1))]}")
            fi
        else
            log_warn "已忽略无效编号：$choice"
        fi
    done
    ((${#SELECTED_DATABASES[@]} > 0)) || { log_err '未选择任何有效的数据库编号。'; return 1; }
}

add_database_to_ag_internal() {
    local primary=$1 database=$2 group_name=${3:-$AG_NAME} db_id db_status recovery existing_ag
    db_id=$(sql_ident "$database") || return 1
    if ! sql_database_exists "$primary" "$database"; then
        db_status=$?
        ((db_status == 2)) && log_err "无法连接主节点 $primary 验证数据库 $database 状态。" || log_err "数据库 $database 不存在于主节点 $primary，跳过加入 AG [$group_name]。"
        return 1
    fi
    existing_ag=$(database_ag_name "$primary" "$database") || return 1
    if [[ -n "${existing_ag//[[:space:]]/}" ]]; then
        [[ "$existing_ag" == "$group_name" ]] && { log_warn "数据库 $database 已在 AG [$group_name] 中，跳过。"; return 0; }
        log_err "数据库 $database 已属于 AG [$existing_ag]，拒绝重复加入 [$group_name]。"
        return 1
    fi
    recovery=$(sql_query "$primary" master \
        "SET NOCOUNT ON; SELECT recovery_model_desc FROM sys.databases WHERE name=$(sql_literal "$database");") || return 1
    if [[ "${recovery//[[:space:]]/}" != 'FULL' ]]; then
        log_info "数据库 $database 当前为 ${recovery//[[:space:]]/} 模式，自动切换为 FULL 模式..."
        sql_run_text "$primary" "ALTER DATABASE $db_id SET RECOVERY FULL;" || return 1
    fi
    backup_database_seed "$primary" "$database" || return 1
    sql_run_text "$primary" "ALTER AVAILABILITY GROUP $(sql_ident "$group_name") ADD DATABASE $db_id;" || return 1
    log_info "数据库 $database 已加入 AG [$group_name]。"
    if [[ "$group_name" == "$LOG_AG_NAME" ]]; then
        log_warn "提示：$database 已开启 FULL 模式并加入 [$LOG_AG_NAME]，请务必在 SQL Server Agent 配置定时 BACKUP LOG 任务防止 /log 盘被事务日志撑满。"
    fi
}

manage_database_ag() {
    local action=$1 group_name primary entry database db_id existing_ag confirm_code select_mode
    local -a db_names=()
    [[ "$action" == 'add' ]] && { select_target_ag '将数据库加入 AG' || return 0; } || { select_target_ag '将数据库移出 AG' || return 0; }
    group_name=$ACTIVE_AG_NAME
    primary=$(resolve_ag_primary_ip "$group_name") || return 1
    ag_exists_named "$primary" "$group_name" || { log_err "AG [$group_name] 尚未创建，请先执行 [1] 创建 AG。"; return 1; }

    [[ "$group_name" == "$LOG_AG_NAME" ]] && select_mode='log_ag_only' || select_mode='ag_only'
    [[ "$action" == 'add' ]] && { select_databases "加入 AG [$group_name]" "$select_mode" || return 0; } || { select_databases "移出 AG [$group_name]" "$select_mode" || return 0; }

    for entry in "${SELECTED_DATABASES[@]}"; do
        IFS='|' read -r database _ _ _ <<< "$entry"
        db_names+=("$database")
    done

    if [[ "$action" == 'add' ]]; then
        confirm_code=$( ((${#db_names[@]} == 1)) && printf 'ADD-%s' "${db_names[0]}" || printf 'ADD-%s-DBS' "$group_name" )
        confirm_exact "$confirm_code" "确认将以下数据库加入 AG [$group_name] (主副本 $primary)：${db_names[*]}" || return 0
        for database in "${db_names[@]}"; do
            add_database_to_ag_internal "$primary" "$database" "$group_name" || return 1
        done
    else
        confirm_code=$( ((${#db_names[@]} == 1)) && printf 'REMOVE-%s' "${db_names[0]}" || printf 'REMOVE-%s-DBS' "$group_name" )
        confirm_exact "$confirm_code" "确认将以下数据库从 AG [$group_name] 移出：${db_names[*]}" || return 0
        for database in "${db_names[@]}"; do
            db_id=$(sql_ident "$database") || return 1
            existing_ag=$(database_ag_name "$primary" "$database") || return 1
            [[ -z "${existing_ag//[[:space:]]/}" ]] && { log_warn "数据库 $database 当前不属于任何 AG，跳过。"; continue; }
            [[ "$existing_ag" == "$group_name" ]] || { log_err "数据库 $database 属于 AG [$existing_ag]，拒绝从 [$group_name] 移出。"; return 1; }
            sql_run_text "$primary" "ALTER AVAILABILITY GROUP $(sql_ident "$group_name") REMOVE DATABASE $db_id;" || return 1
            log_info "数据库 $database 已从 AG [$group_name] 移出。"
        done
    fi
    sleep 2
    verify_ag "$primary" "$group_name"
}

backup_database_seed() {
    local server=$1 database=$2 db_id stamp backup_path host_tag
    db_id=$(sql_ident "$database") || return 1
    stamp=$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM
    host_tag=${server//[^A-Za-z0-9_-]/_}
    backup_path="$BACKUP_DIR/${database}_${host_tag}_ag_seed_${stamp}.bak"
    ssh_run "$server" "docker exec '$DOCKER_CONTAINER_NAME' test -w '$BACKUP_DIR'" || { log_err "AG 种子备份目录在容器内不可写：$server:$BACKUP_DIR"; return 1; }
    log_info "为 AG 自动种子创建完整备份：$backup_path"
    sql_run_text "$server" "BACKUP DATABASE $db_id TO DISK=$(sql_literal "$backup_path") WITH COMPRESSION, CHECKSUM, INIT, STATS=10;
RESTORE VERIFYONLY FROM DISK=$(sql_literal "$backup_path") WITH CHECKSUM;"
}

remove_replica() {
    local group_name primary replica_name replica_host replica_id idx valid_idx=0 ag_dbs_raw db clean_dbs
    local -a ag_dbs=()
    select_target_ag '移除 AG 副本' || return 0
    group_name=$ACTIVE_AG_NAME
    ag_member_indices "$group_name" || return 1
    primary=$(resolve_ag_primary_ip "$group_name") || return 1
    ag_exists_named "$primary" "$group_name" || { log_err "AG [$group_name] 尚未创建。"; return 1; }

    printf 'AG [%s] 可选从副本：\n' "$group_name"
    for idx in "${TARGET_AG_INDICES[@]}"; do
        [[ "${DK_NODE_IPS[$idx]}" != "$primary" ]] && printf '  [%d] %s (%s)\n' "$((idx + 1))" "${DK_NODE_NAMES[$idx]}" "${DK_NODE_IPS[$idx]}"
    done
    read -r -p '输入要移除的从副本编号 (输入 0 取消): ' replica_id
    [[ "$replica_id" == 0 ]] && return 0
    [[ "$replica_id" =~ ^[0-9]+$ ]] || { log_err '编号无效。'; return 1; }
    idx=$((replica_id - 1))
    for valid_idx in "${TARGET_AG_INDICES[@]}"; do
        if [[ "$valid_idx" == "$idx" && "${DK_NODE_IPS[$idx]}" != "$primary" ]]; then
            valid_idx='OK'; break
        fi
    done
    [[ "$valid_idx" == 'OK' ]] || { log_err "选择的节点不是 AG [$group_name] 的从副本。"; return 1; }

    replica_name=${DK_NODE_NAMES[$idx]}
    replica_host=${DK_NODE_IPS[$idx]}
    confirm_exact "REMOVE-$replica_name" "从 AG [$group_name] 移除副本 $replica_name ($replica_host)" || return 0

    ag_dbs_raw=$(sql_query "$primary" master \
        "SET NOCOUNT ON; SELECT adc.database_name FROM sys.availability_databases_cluster AS adc JOIN sys.availability_groups AS ag ON ag.group_id=adc.group_id WHERE ag.name=$(sql_literal "$group_name");" 2>/dev/null || true)
    while IFS= read -r db; do
        db=${db//[[:space:]]/}
        [[ -n "$db" ]] && ag_dbs+=("$db")
    done <<< "$ag_dbs_raw"

    if sql_query "$primary" master \
        "SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_replicas WHERE group_id=(SELECT group_id FROM sys.availability_groups WHERE name=$(sql_literal "$group_name")) AND replica_server_name=$(sql_literal "$replica_name")) THEN 1 ELSE 0 END;" \
        | grep -q '^1$'; then
        sql_run_text "$primary" "ALTER AVAILABILITY GROUP $(sql_ident "$group_name") REMOVE REPLICA ON $(sql_literal "$replica_name");" || return 1
        log_info "已从主节点 AG [$group_name] 移除副本 $replica_name。"
    else
        log_warn "主节点 AG [$group_name] 中已无副本 $replica_name，继续检查从节点本地孤儿元数据..."
    fi

    if ag_exists_named "$replica_host" "$group_name" 2>/dev/null; then
        log_info "正在清理从节点 $replica_name ($replica_host) 本地残留的 AG [$group_name] 元数据..."
        sql_run_text "$replica_host" "DROP AVAILABILITY GROUP $(sql_ident "$group_name");" || \
            log_warn "清理 $replica_name 本地 AG 元数据失败，可上线后手动执行 DROP AVAILABILITY GROUP [$group_name]。"
    fi

    if ((${#ag_dbs[@]} > 0)); then
        read -r -p "是否同时清理从节点 $replica_name ($replica_host) 上已脱离 [$group_name] 的旧副本数据库 (${ag_dbs[*]})？(Y/n): " clean_dbs
        if [[ "${clean_dbs,,}" != n ]]; then
            for db in "${ag_dbs[@]}"; do
                log_info "正在清理 $replica_name ($replica_host) 上的旧副本数据库 [$db]..."
                drop_database_everywhere "$db" "$replica_host" || log_warn "清理 $replica_host 上的 [$db] 未完成。"
            done
        fi
    fi
    sleep 2
    verify_ag "$primary" "$group_name"
}

drop_ag() {
    local group_name primary
    select_target_ag '删除 AG' || return 0
    group_name=$ACTIVE_AG_NAME
    primary=$(resolve_ag_primary_ip "$group_name") || return 1
    ag_exists_named "$primary" "$group_name" || { log_err "AG [$group_name] 不存在。"; return 1; }
    printf '%s\n' '警告：删除 AG 不会删除用户数据库，但会停止其 AG 同步。'
    confirm_exact "DROP-AG-$group_name" "确认删除整个 AG [$group_name]" || return 0
    sql_run_text "$primary" "DROP AVAILABILITY GROUP $(sql_ident "$group_name");"
}

add_replica_menu() { create_ag; }

show_status() {
    local idx primary
    primary=$(primary_ip) || true
    if [[ -n "$primary" ]]; then
        printf '\n===== Docker Swarm 节点状态 =====\n'
        ssh_run "$primary" 'docker node ls' || log_warn '无法获取 Swarm 节点状态。'
    fi
    for idx in "${!DK_NODE_IPS[@]}"; do
        printf '\n===== %s (%s) =====\n' "${DK_NODE_NAMES[$idx]}" "${DK_NODE_IPS[$idx]}"
        verify_ag "${DK_NODE_IPS[$idx]}" || return 1
    done
}

read_new_password() {
    local first second
    while true; do
        read -r -s -p '输入 SQL 用户密码: ' first; printf '\n'
        read -r -s -p '再次输入密码: ' second; printf '\n'
        if [[ "$first" != "$second" ]] || ! password_policy_ok "$first"; then
            log_warn '密码不一致或不符合 SQL Server 密码策略。'
            unset first second; continue
        fi
        NEW_USER_PASSWORD=$first; unset first second; return 0
    done
}

select_user_permissions() {
    local raw normalized lower choice
    local -a perms=()
    local -A picked=()
    printf '\n请选择要授予的权限（支持单选、逗号多选如 1,2,3，或输入 0/all 全选）：\n'
    printf '  [0] ALL            （全部权限：读写 + 执行存储过程 + db_owner）\n'
    printf '  [1] db_datareader  （只读：SELECT）\n'
    printf '  [2] db_datawriter  （写入：INSERT / UPDATE / DELETE）\n'
    printf '  [3] EXECUTE        （执行所有存储过程/函数：GRANT EXECUTE）\n'
    printf '  [4] db_owner       （完全控制：含建表/改结构及库内全部权限）\n'
    read -r -p '请输入权限编号 (例如 1,2,3 或 0/all，直接回车取消): ' raw
    [[ -n "${raw//[[:space:]]/}" ]] || { log_warn '已取消权限选择。'; return 1; }

    normalized=${raw//,/ }
    lower=${normalized,,}
    if [[ " $lower " == *" 0 "* || " $lower " == *" all "* ]]; then
        CHOSEN_PERMS='db_datareader,db_datawriter,EXECUTE,db_owner'
        return 0
    fi
    for choice in $normalized; do
        case "$choice" in
            1) [[ -z "${picked[1]+x}" ]] && { picked[1]=1; perms+=('db_datareader'); } ;;
            2) [[ -z "${picked[2]+x}" ]] && { picked[2]=1; perms+=('db_datawriter'); } ;;
            3) [[ -z "${picked[3]+x}" ]] && { picked[3]=1; perms+=('EXECUTE'); } ;;
            4) [[ -z "${picked[4]+x}" ]] && { picked[4]=1; perms+=('db_owner'); } ;;
            *) log_warn "已忽略无效权限编号：$choice" ;;
        esac
    done
    ((${#perms[@]} > 0)) || { log_err '未选择任何有效权限编号。'; return 1; }
    local IFS=','
    CHOSEN_PERMS="${perms[*]}"
}

grant_user_database() {
    local host=$1 database=$2 user=$3 perm_spec=$4 user_id perm grants=''
    local -a perm_list=()
    user_id=$(sql_ident "$user") || return 1
    case "$perm_spec" in
        OWNER) perm_spec='db_owner,db_datareader,db_datawriter' ;;
        RW) perm_spec='db_datareader,db_datawriter' ;;
        RO) perm_spec='db_datareader' ;;
    esac
    IFS=',' read -r -a perm_list <<< "$perm_spec"
    for perm in "${perm_list[@]}"; do
        case "$perm" in
            db_owner|db_datareader|db_datawriter)
                grants+="IF NOT EXISTS (SELECT 1 FROM sys.database_role_members AS drm JOIN sys.database_principals AS r ON r.principal_id=drm.role_principal_id JOIN sys.database_principals AS m ON m.principal_id=drm.member_principal_id WHERE r.name=N'$perm' AND m.name=$(sql_literal "$user")) ALTER ROLE [$perm] ADD MEMBER $user_id;"$'\n'
                ;;
            EXECUTE)
                grants+="GRANT EXECUTE TO $user_id;"$'\n'
                ;;
            *) log_err "权限项无效：$perm"; return 1 ;;
        esac
    done
    [[ -n "$grants" ]] || { log_err '未解析到任何有效授权项。'; return 1; }
    sql_run_text "$host" "SET NOCOUNT ON;
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = $(sql_literal "$user"))
    CREATE USER $user_id FOR LOGIN $user_id;
ELSE
    ALTER USER $user_id WITH LOGIN = $user_id;
GO
SET NOCOUNT ON;
$grants" "$database" || return 1
    log_info "[OK] 已在 $host/$database 为 [$user] 授予权限：$perm_spec"
}

create_user_and_grant() {
    local username perms sid_hex sid existing_sid host_sid login_sql primary entry database host
    local need_create_login=0
    local -a target_dbs=()
    CHOSEN_PERMS=''

    read -r -p '请输入登录名（仅字母、数字、下划线）: ' username
    [[ "$username" =~ ^[A-Za-z_][A-Za-z0-9_]{0,127}$ ]] || { log_err '登录名格式无效。'; return 1; }
    select_user_permissions || return 0
    perms=$CHOSEN_PERMS

    select_databases "为 [$username] 授权" all || return 0
    for entry in "${SELECTED_DATABASES[@]}"; do
        IFS='|' read -r database _ _ _ <<< "$entry"
        target_dbs+=("$database")
    done

    primary=$(current_ag_primary_ip) || return 1
    existing_sid=''
    for host in "${DK_NODE_IPS[@]}"; do
        host_sid=$(sql_query "$host" master \
            "SET NOCOUNT ON; SELECT ISNULL(CONVERT(NVARCHAR(100), SUSER_SID($(sql_literal "$username")), 1), N'');" 2>/dev/null || true)
        host_sid=${host_sid//[[:space:]]/}
        if [[ "$host_sid" =~ ^0x[0-9A-Fa-f]+$ ]]; then
            if [[ -z "$existing_sid" ]]; then
                existing_sid=$host_sid
            elif [[ "${existing_sid^^}" != "${host_sid^^}" ]]; then
                log_err "节点 $host 上登录名 [$username] 的 SID ($host_sid) 与其他节点 ($existing_sid) 不一致，拒绝自动同步。"
                return 1
            fi
        else
            need_create_login=1
        fi
    done

    if [[ -n "$existing_sid" ]]; then
        sid=$existing_sid
        if ((need_create_login == 0)); then
            log_info "所有节点均已存在登录 [$username] (SID: $sid)，将直接补充/同步数据库权限。"
        else
            log_info "检测到已有登录 [$username]，将沿用原 SID ($sid) 为缺失节点补建登录并同步权限。"
            read_new_password || return 1
        fi
    else
        read_new_password || return 1
        sid_hex=$(openssl rand -hex 16 | tr '[:lower:]' '[:upper:]')
        sid="0x$sid_hex"
        need_create_login=1
    fi

    printf '\n即将执行的用户与授权计划：\n'
    printf '  登录名   ：%s (SID: %s)\n' "$username" "$sid"
    printf '  权限组合 ：%s\n' "$perms"
    printf '  目标库   ：%s\n\n' "${target_dbs[*]}"
    confirm_exact "CREATE-USER-$username" "确认同步登录并授予以上权限" || { unset NEW_USER_PASSWORD; return 0; }

    if ((need_create_login == 1)); then
        login_sql="IF SUSER_SID($(sql_literal "$username")) IS NOT NULL AND SUSER_SID($(sql_literal "$username")) <> $sid THROW 51001, 'Existing login SID mismatch; refusing to remap users.', 1;
IF SUSER_ID($(sql_literal "$username")) IS NULL CREATE LOGIN $(sql_ident "$username") WITH PASSWORD=$(sql_literal "$NEW_USER_PASSWORD"), SID=$sid, CHECK_POLICY=ON;"
        for host in "${DK_NODE_IPS[@]}"; do
            sql_run_text "$host" "$login_sql" || { unset NEW_USER_PASSWORD; return 1; }
        done
    fi

    for database in "${target_dbs[@]}"; do
        grant_user_for_database "$database" "$username" "$perms" "$primary" || { unset NEW_USER_PASSWORD; return 1; }
    done
    unset NEW_USER_PASSWORD
    log_info "用户 $username 权限 ($perms) 已同步完成；AG 数据库（含 ClusterAG/LogAG）角色已在对应主副本授权并同步。"
}

drop_user_and_login() {
    local username primary host database
    read -r -p '请输入要删除的登录名: ' username
    [[ "$username" =~ ^[A-Za-z_][A-Za-z0-9_]{0,127}$ ]] || { log_err '登录名格式无效。'; return 1; }
    primary=$(current_ag_primary_ip) || return 1
    confirm_exact "DROP-USER-$username" "删除 $username 在配置数据库中的用户及所有节点登录" || return 0

    for database in "${AG_DBS[@]}" "${NON_AG_DBS[@]}"; do
        drop_user_for_database "$database" "$username" "$primary" || return 1
    done
    for host in "${DK_NODE_IPS[@]}"; do
        sql_run_text "$host" "IF SUSER_ID($(sql_literal "$username")) IS NOT NULL DROP LOGIN $(sql_ident "$username");" || return 1
    done
    log_info "用户 $username 的数据库用户和实例登录已清理。"
}

database_ag_name() {
    local preferred_server=$1 database=$2 host res=''
    if [[ -n "$preferred_server" ]]; then
        res=$(sql_query "$preferred_server" master \
            "SET NOCOUNT ON; SELECT TOP (1) ag.name FROM sys.availability_databases_cluster AS adc JOIN sys.availability_groups AS ag ON ag.group_id=adc.group_id WHERE adc.database_name=$(sql_literal "$database");" 2>/dev/null) || return 1
        res=${res//[[:space:]]/}
        [[ -n "$res" ]] && { printf '%s' "$res"; return 0; }
    fi
    for host in "${DK_NODE_IPS[@]}"; do
        [[ "$host" == "$preferred_server" ]] && continue
        res=$(sql_query "$host" master \
            "SET NOCOUNT ON; SELECT TOP (1) ag.name FROM sys.availability_databases_cluster AS adc JOIN sys.availability_groups AS ag ON ag.group_id=adc.group_id WHERE adc.database_name=$(sql_literal "$database");" 2>/dev/null) || continue
        res=${res//[[:space:]]/}
        [[ -n "$res" ]] && { printf '%s' "$res"; return 0; }
    done
    printf ''
}

current_primary_for_ag() {
    local group_name=$1 host result
    for host in "${DK_NODE_IPS[@]}"; do
        result=$(sql_query "$host" master \
            "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_groups AS ag JOIN sys.availability_replicas AS ar ON ar.group_id=ag.group_id JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id=ar.replica_id WHERE ag.name=$(sql_literal "$group_name") AND ars.is_local=1 AND ars.role_desc='PRIMARY') THEN 1 ELSE 0 END;") || continue
        [[ "${result//[[:space:]]/}" == 1 ]] && { printf '%s' "$host"; return 0; }
    done
    log_err "无法定位 AG [$group_name] 的在线主副本。"
    return 1
}

grant_user_for_database() {
    local database=$1 username=$2 role=$3 main_host=$4 group_name target writable status
    group_name=$(database_ag_name "$main_host" "$database") || return 1
    if [[ -n "${group_name//[[:space:]]/}" ]]; then
        target=$(current_primary_for_ag "$group_name") || return 1
        sql_database_exists "$target" "$database" || { log_err "AG [$group_name] 主节点 $target 上找不到数据库 $database。"; return 1; }
        writable=$(sql_query "$target" master "SET NOCOUNT ON; SELECT CASE WHEN DATABASEPROPERTYEX($(sql_literal "$database"),'Updateability')='READ_WRITE' THEN 1 ELSE 0 END;") || return 1
        [[ "${writable//[[:space:]]/}" == 1 ]] || { log_err "$target/$database 当前不可写。"; return 1; }
        grant_user_database "$target" "$database" "$username" "$role"
        return $?
    fi
    for target in "${DK_NODE_IPS[@]}"; do
        if sql_database_exists "$target" "$database"; then
            writable=$(sql_query "$target" master "SET NOCOUNT ON; SELECT CASE WHEN DATABASEPROPERTYEX($(sql_literal "$database"),'Updateability')='READ_WRITE' THEN 1 ELSE 0 END;") || return 1
            if [[ "${writable//[[:space:]]/}" == 1 ]]; then
                grant_user_database "$target" "$database" "$username" "$role" || return 1
            fi
        else
            status=$?; ((status == 1)) || { log_err "无法确认 $target/$database 状态。"; return 1; }
        fi
    done
}

drop_user_database_on_host() {
    local host=$1 database=$2 username=$3 principal
    principal=$(sql_query "$host" "$database" \
        "SET NOCOUNT ON; SELECT CASE WHEN DATABASE_PRINCIPAL_ID($(sql_literal "$username")) IS NULL THEN 0 WHEN EXISTS(SELECT 1 FROM sys.schemas WHERE principal_id=DATABASE_PRINCIPAL_ID($(sql_literal "$username"))) OR EXISTS(SELECT 1 FROM sys.objects WHERE principal_id=DATABASE_PRINCIPAL_ID($(sql_literal "$username"))) OR EXISTS(SELECT 1 FROM sys.database_principals WHERE owning_principal_id=DATABASE_PRINCIPAL_ID($(sql_literal "$username"))) THEN 2 ELSE 1 END;") || return 1
    case "${principal//[[:space:]]/}" in
        0) return 0 ;;
        2) log_err "$host/$database 中 $username 拥有对象或角色；请先转移所有权。"; return 1 ;;
        1) sql_run_text "$host" "DROP USER $(sql_ident "$username");" "$database" ;;
        *) log_err "无法解析 $host/$database 中用户 $username 的状态。"; return 1 ;;
    esac
}

drop_user_for_database() {
    local database=$1 username=$2 main_host=$3 group_name target writable status
    group_name=$(database_ag_name "$main_host" "$database") || return 1
    if [[ -n "${group_name//[[:space:]]/}" ]]; then
        target=$(current_primary_for_ag "$group_name") || return 1
        writable=$(sql_query "$target" master "SET NOCOUNT ON; SELECT CASE WHEN DATABASEPROPERTYEX($(sql_literal "$database"),'Updateability')='READ_WRITE' THEN 1 ELSE 0 END;") || return 1
        [[ "${writable//[[:space:]]/}" == 1 ]] || { log_err "$target/$database 当前不可写。"; return 1; }
        drop_user_database_on_host "$target" "$database" "$username"
        return $?
    fi
    for target in "${DK_NODE_IPS[@]}"; do
        if sql_database_exists "$target" "$database"; then
            writable=$(sql_query "$target" master "SET NOCOUNT ON; SELECT CASE WHEN DATABASEPROPERTYEX($(sql_literal "$database"),'Updateability')='READ_WRITE' THEN 1 ELSE 0 END;") || return 1
            [[ "${writable//[[:space:]]/}" == 1 ]] || continue
            drop_user_database_on_host "$target" "$database" "$username" || return 1
        else
            status=$?; ((status == 1)) || { log_err "无法确认 $target/$database 状态。"; return 1; }
        fi
    done
}

drop_database_everywhere() {
    local database=$1 server=$2 db_id db_lit
    db_id=$(sql_ident "$database") || return 1
    db_lit=$(sql_literal "$database")
    sql_run_text "$server" "SET NOCOUNT ON;
IF DB_ID($db_lit) IS NOT NULL
BEGIN
    DECLARE @DbState NVARCHAR(60);
    SELECT @DbState = state_desc FROM sys.databases WHERE name = $db_lit;
    IF ISNULL(SERVERPROPERTY('IsHadrEnabled'), 0) = 1
        BEGIN TRY ALTER DATABASE $db_id SET HADR OFF; END TRY BEGIN CATCH END CATCH;
    BEGIN TRY ALTER DATABASE $db_id SET PARTNER OFF; END TRY BEGIN CATCH END CATCH;
    BEGIN TRY EXEC sp_removedbreplication $db_lit; END TRY BEGIN CATCH END CATCH;
    DECLARE @KillSQL NVARCHAR(MAX) = N'';
    SELECT @KillSQL = @KillSQL + N'KILL ' + CAST(session_id AS NVARCHAR(10)) + N'; '
    FROM sys.dm_exec_sessions WHERE database_id = DB_ID($db_lit) AND session_id <> @@SPID;
    IF LEN(@KillSQL) > 0 BEGIN TRY EXEC(@KillSQL); END TRY BEGIN CATCH END CATCH;
    IF @DbState NOT IN ('RESTORING', 'OFFLINE')
    BEGIN
        BEGIN TRY
            ALTER DATABASE $db_id SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
            ALTER DATABASE $db_id SET OFFLINE WITH ROLLBACK IMMEDIATE;
            ALTER DATABASE $db_id SET ONLINE;
        END TRY BEGIN CATCH END CATCH;
    END
    DROP DATABASE $db_id;
    PRINT N'[SUCCESS] Dropped database: ' + $db_lit;
END"
}

backup_database_safety() {
    local server=$1 database=$2 db_id stamp backup_path host_tag
    if ! sql_database_exists "$server" "$database"; then
        local db_status=$?
        ((db_status == 1)) && return 0
        log_err "无法连接 $server 检查数据库 $database；拒绝跳过保护备份。"
        return 1
    fi
    db_id=$(sql_ident "$database") || return 1
    stamp=$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM
    host_tag=${server//[^A-Za-z0-9_-]/_}
    backup_path="$BACKUP_DIR/${database}_${host_tag}_before_change_${stamp}.bak"
    ssh_run "$server" "docker exec '$DOCKER_CONTAINER_NAME' test -w '$BACKUP_DIR'" || { log_err "备份目录在容器内不可写：$server:$BACKUP_DIR"; return 1; }
    log_info "先创建覆盖前安全备份：$backup_path"
    sql_run_text "$server" "BACKUP DATABASE $db_id TO DISK=$(sql_literal "$backup_path") WITH COPY_ONLY, COMPRESSION, CHECKSUM, INIT, STATS=10;
RESTORE VERIFYONLY FROM DISK=$(sql_literal "$backup_path") WITH CHECKSUM;"
}

restore_selected_database() {
    local entry database backup custom_data custom_log primary log_primary
    local target data_path log_path data_literal log_literal backup_literal db_id
    local pending_file pending_ag ag_name ag_primary current_ag requested_backup avail_baks local_avail retry_ans
    local server idx was_ag do_backup=0 backup_answer confirm_code auto_add_ag
    local any_existing=0 db_status rc check_failed state_label src_label
    local -a plan_dbs=() plan_baks=() plan_targets=() plan_data_paths=() plan_log_paths=() plan_need_sync=()
    local -a newly_restored_ag_dbs=() newly_restored_log_dbs=()

    primary=$(resolve_ag_primary_ip "$AG_NAME") || return 1
    log_primary=$(resolve_ag_primary_ip "$LOG_AG_NAME") || return 1
    select_databases '还原' restore "$primary" "$log_primary" || return 0

    for entry in "${SELECTED_DATABASES[@]}"; do
        IFS='|' read -r database backup custom_data custom_log <<< "$entry"
        is_ag_database_configured "$database" && target=$primary || target=$log_primary
        data_path=${custom_data:-$DATA_DIR}
        log_path=${custom_log:-$LOG_DIR}
        if [[ "$data_path" == "$EXTRA_LOG_MOUNT" || "$data_path" == "$EXTRA_LOG_MOUNT/"* || "$log_path" == "$EXTRA_LOG_MOUNT" || "$log_path" == "$EXTRA_LOG_MOUNT/"* ]]; then
            ssh_run "$target" "docker exec '$DOCKER_CONTAINER_NAME' test -d '$EXTRA_LOG_MOUNT'" || { log_err "目标节点 $target 容器内未挂载目录 $EXTRA_LOG_MOUNT，拒绝还原 $database。"; return 1; }
        fi
        plan_dbs+=("$database"); plan_baks+=("$backup"); plan_targets+=("$target")
        plan_data_paths+=("$data_path"); plan_log_paths+=("$log_path"); plan_need_sync+=(0)
    done

    if ((${#plan_dbs[@]} == 1)); then
        database=${plan_dbs[0]}; backup=${plan_baks[0]}; target=${plan_targets[0]}
        while true; do
            rc=0
            check_remote_backup_readable "$target" "$backup" || rc=$?
            if ((rc == 0)); then
                log_info "[OK] 已在目标节点 $target 检测到备份文件：$BACKUP_DIR/$backup"
            elif ((rc == 1)) && check_local_backup_readable "$backup"; then
                log_info "[OK] 目标节点 $target 暂无 $backup，已在当前服务器 $BACKUP_DIR/$backup 找到，确认后将自动传输至目标节点。"
            elif ((rc == 1)); then
                log_warn "目标节点 $target 和当前服务器的 $BACKUP_DIR 目录下均未找到备份文件：$backup"
                local_avail=$(list_local_backups)
                avail_baks=$(list_remote_backups "$target")
                if [[ -n "$local_avail" ]]; then
                    printf '  当前服务器 %s 下的可用 .bak 文件：\n' "$BACKUP_DIR"
                    printf '    - %s\n' $local_avail
                fi
                if [[ -n "$avail_baks" ]]; then
                    printf '  目标节点 %s:%s 下的可用 .bak 文件：\n' "$target" "$BACKUP_DIR"
                    printf '    - %s\n' $avail_baks
                fi
                [[ -z "$local_avail" && -z "$avail_baks" ]] && printf '  请先将 .bak 备份文件放入当前服务器的 %s 目录。\n' "$BACKUP_DIR"
            else
                log_warn "文件 $target:$BACKUP_DIR/$backup 存在，但容器无读取权限（或 SSH 探测失败）。"
            fi

            read -r -p "输入备份文件名（默认 $backup；回车确认/重检，输入 q 取消）: " requested_backup
            [[ "${requested_backup,,}" == q ]] && return 0
            backup=${requested_backup:-$backup}
            [[ "$backup" =~ ^[A-Za-z0-9._-]+\.bak$ ]] || { log_warn '备份文件名只允许字母、数字、点、下划线和连字符，并以 .bak 结尾，请重试。'; continue; }

            rc=0
            check_remote_backup_readable "$target" "$backup" || rc=$?
            if ((rc == 0)); then
                plan_baks[0]=$backup; plan_need_sync[0]=0
                log_info "[OK] 备份文件检测通过（目标节点已有）：$target:$BACKUP_DIR/$backup"
                break
            elif ((rc == 1)) && check_local_backup_readable "$backup"; then
                plan_baks[0]=$backup; plan_need_sync[0]=1
                log_info "[OK] 备份文件检测通过（将从当前服务器自动传输到 $target）：$BACKUP_DIR/$backup"
                break
            elif ((rc == 1)); then
                log_warn "目标节点 $target 与当前服务器 $BACKUP_DIR 均未找到 $backup，请放入文件后重试或输入其他文件名。"
            else
                log_warn "$target:$BACKUP_DIR/$backup 无法被容器读取，请检查权限后重试。"
            fi
        done
    else
        while true; do
            check_failed=0
            printf '\n正在批量检测选中数据库的 .bak 备份文件 (%s)：\n' "$BACKUP_DIR"
            printf '  %-14s %-16s %-20s %-18s\n' '数据库' '目标节点' '备份文件' '检测结果'
            for idx in "${!plan_dbs[@]}"; do
                rc=0
                check_remote_backup_readable "${plan_targets[$idx]}" "${plan_baks[$idx]}" || rc=$?
                if ((rc == 0)); then
                    state_label='[目标已就绪]'; plan_need_sync[$idx]=0
                elif ((rc == 1)) && check_local_backup_readable "${plan_baks[$idx]}"; then
                    state_label='[本机将自动传输]'; plan_need_sync[$idx]=1
                elif ((rc == 1)); then
                    state_label='[缺失]'; plan_need_sync[$idx]=0; check_failed=1
                elif ((rc == 2)); then
                    state_label='[容器无读权限]'; plan_need_sync[$idx]=0; check_failed=1
                else
                    state_label='[探测失败]'; plan_need_sync[$idx]=0; check_failed=1
                fi
                printf '  %-14s %-16s %-20s %-18s\n' "${plan_dbs[$idx]}" "${plan_targets[$idx]}" "${plan_baks[$idx]}" "$state_label"
            done
            printf '\n'
            ((check_failed == 0)) && break
            log_warn "部分备份文件缺失或不可读，请先将缺失的 .bak 文件放入当前服务器的 $BACKUP_DIR 目录。"
            read -r -p '放好文件后按回车重新检测，或输入 q 取消返回菜单: ' retry_ans
            [[ "${retry_ans,,}" == q ]] && return 0
        done
    fi

    for idx in "${!plan_dbs[@]}"; do
        if sql_database_exists "${plan_targets[$idx]}" "${plan_dbs[$idx]}"; then
            any_existing=1
        else
            db_status=$?
            ((db_status == 1)) || { log_err "无法连接 ${plan_targets[$idx]} 检查数据库 ${plan_dbs[$idx]} 状态。"; return 1; }
        fi
    done

    printf '\n即将执行的数据库还原计划：\n'
    printf '  %-12s %-15s %-18s %-14s %-18s %-18s\n' '数据库' '目标节点' '备份文件' '文件来源' '数据目录' '日志目录'
    for idx in "${!plan_dbs[@]}"; do
        ((plan_need_sync[idx] == 1)) && src_label='本机自动传输' || src_label='目标已有'
        printf '  %-12s %-15s %-18s %-14s %-18s %-18s\n' \
            "${plan_dbs[$idx]}" "${plan_targets[$idx]}" "${plan_baks[$idx]}" "$src_label" "${plan_data_paths[$idx]}" "${plan_log_paths[$idx]}"
    done
    printf '\n'

    if ((any_existing == 1)); then
        read -r -p '检测到部分目标数据库已存在，覆盖前是否先创建安全备份？(y=先备份 / n=跳过备份，默认 n): ' backup_answer
        [[ "${backup_answer,,}" == y ]] && do_backup=1
    fi

    confirm_code=$( ((${#plan_dbs[@]} == 1)) && printf 'RESTORE-%s' "${plan_dbs[0]}" || printf 'RESTORE-DBS' )
    confirm_exact "$confirm_code" "确认执行以上 ${#plan_dbs[@]} 个数据库的还原任务" || return 0

    for idx in "${!plan_dbs[@]}"; do
        database=${plan_dbs[$idx]}; backup=${plan_baks[$idx]}; target=${plan_targets[$idx]}
        data_path=${plan_data_paths[$idx]}; log_path=${plan_log_paths[$idx]}
        data_literal=$(sql_literal "$data_path"); log_literal=$(sql_literal "$log_path")
        backup_literal=$(sql_literal "$BACKUP_DIR/$backup")
        db_id=$(sql_ident "$database") || return 1
        pending_file="$STATE_DIR/restore_pending_${database}.txt"
        was_ag=0; ag_name=''

        if [[ -s "$pending_file" ]]; then
            IFS= read -r pending_ag < "$pending_file"
            [[ "$pending_ag" == "$AG_NAME" || "$pending_ag" == "$LOG_AG_NAME" ]] || { log_err "恢复续跑标记中的 AG 名 [$pending_ag] 与当前配置不一致。"; return 1; }
            ag_name=$pending_ag; was_ag=1
            log_warn "发现 $database 的 AG [$ag_name] 恢复待完成标记，将按恢复流程续跑。"
        else
            ag_name=$(database_ag_name "$target" "$database") || return 1
            [[ -z "${ag_name//[[:space:]]/}" ]] || was_ag=1
        fi
        if ((was_ag)) && [[ "$ag_name" != "$AG_NAME" && "$ag_name" != "$LOG_AG_NAME" ]]; then
            log_err "数据库 $database 属于未知 AG [$ag_name]，停止处理。"
            return 1
        fi

        if ((was_ag)); then
            ag_primary=$(resolve_ag_primary_ip "$ag_name") || return 1
            target=$ag_primary
        fi

        if ((plan_need_sync[idx] == 1)) || ! check_remote_backup_readable "$target" "$backup"; then
            sync_backup_to_target "$target" "$backup" || return 1
        fi

        log_info ">>> 正在向 $target 还原数据库 [$database] (备份: $BACKUP_DIR/$backup)..."
        if ((was_ag)); then
            ((do_backup == 1)) && { backup_database_safety "$ag_primary" "$database" || return 1; }
            if [[ ! -s "$pending_file" ]]; then
                (umask 077; printf '%s\n' "$ag_name" > "$pending_file")
                chmod 600 "$pending_file"
            fi
            current_ag=$(database_ag_name "$ag_primary" "$database") || return 1
            [[ -n "${current_ag//[[:space:]]/}" ]] && { sql_run_text "$ag_primary" "ALTER AVAILABILITY GROUP $(sql_ident "$ag_name") REMOVE DATABASE $db_id;" || return 1; }
            for server in "${DK_NODE_IPS[@]}"; do
                drop_database_everywhere "$database" "$server" || return 1
            done
        else
            ((do_backup == 1)) && { backup_database_safety "$target" "$database" || return 1; }
            drop_database_everywhere "$database" "$target" || return 1
        fi

        ssh_run "$target" "install -d -o '$MSSQL_UID' -g '$MSSQL_GID' -m 0750 '$data_path' '$log_path' && chown '${MSSQL_UID}:${MSSQL_GID}' '$data_path' '$log_path'" || return 1
        sql_run_text "$target" "SET NOCOUNT ON;
DECLARE @BackupFile NVARCHAR(512) = $backup_literal;
DECLARE @DatabaseName SYSNAME = $(sql_literal "$database");
DECLARE @DataPath NVARCHAR(4000) = $data_literal;
DECLARE @LogPath NVARCHAR(4000) = $log_literal;
CREATE TABLE #BackupFiles (
    LogicalName NVARCHAR(128), PhysicalName NVARCHAR(260), Type CHAR(1), FileGroupName NVARCHAR(128),
    Size DECIMAL(20,0), MaxSize DECIMAL(20,0), FileId BIGINT, CreateLSN DECIMAL(25,0), DropLSN DECIMAL(25,0),
    UniqueId UNIQUEIDENTIFIER, ReadOnlyLSN DECIMAL(25,0), ReadWriteLSN DECIMAL(25,0), BackupSizeInBytes BIGINT,
    SourceBlockSize INT, FileGroupId INT, LogGroupGUID UNIQUEIDENTIFIER, DifferentialBaseLSN DECIMAL(25,0),
    DifferentialBaseGUID UNIQUEIDENTIFIER, IsReadOnly BIT, IsPresent BIT, TDEThumbprint VARBINARY(32), SnapshotUrl NVARCHAR(360)
);
DECLARE @FileListSQL NVARCHAR(MAX) = N'RESTORE FILELISTONLY FROM DISK = ' + QUOTENAME(@BackupFile, '''');
INSERT INTO #BackupFiles EXEC(@FileListSQL);
DECLARE @Moves NVARCHAR(MAX) = N'';
SELECT @Moves = @Moves + N', MOVE N''' + REPLACE(LogicalName, N'''', N'''''') + N''' TO N''' +
    REPLACE(@DataPath + CASE WHEN RIGHT(@DataPath, 1) = N'/' THEN N'' ELSE N'/' END + @DatabaseName + N'_data_' + CONVERT(NVARCHAR(20), FileId) +
        CASE WHEN FileId = 1 THEN N'.mdf' ELSE N'.ndf' END, N'''', N'''''') + N''''
FROM #BackupFiles WHERE Type = 'D';
SELECT @Moves = @Moves + N', MOVE N''' + REPLACE(LogicalName, N'''', N'''''') + N''' TO N''' +
    REPLACE(@LogPath + CASE WHEN RIGHT(@LogPath, 1) = N'/' THEN N'' ELSE N'/' END + @DatabaseName + N'_log_' + CONVERT(NVARCHAR(20), FileId) + N'.ldf', N'''', N'''''') + N''''
FROM #BackupFiles WHERE Type = 'L';
IF LEN(@Moves) = 0 THROW 51002, 'Backup contains no data/log files.', 1;
DECLARE @RestoreSQL NVARCHAR(MAX) = N'RESTORE DATABASE ' + QUOTENAME(@DatabaseName) + N' FROM DISK = ' + QUOTENAME(@BackupFile, '''') + N' WITH REPLACE, RECOVERY, STATS = 10' + @Moves + N';';
EXEC(@RestoreSQL);" || return 1

        if ((was_ag)); then
            add_database_to_ag_internal "$ag_primary" "$database" "$ag_name" || { log_err "数据库 $database 已恢复，但重新加入 AG [$ag_name] 失败；请通过 [3] 手动完成加入。"; return 1; }
            rm -f -- "$pending_file"
        elif is_ag_database_configured "$database"; then
            newly_restored_ag_dbs+=("$database")
        elif is_log_ag_database_configured "$database"; then
            newly_restored_log_dbs+=("$database")
        fi
        log_info "数据库 $database 已在 $target 完成还原。"
    done

    if ((${#newly_restored_ag_dbs[@]} > 0)) && ag_exists_named "$primary" "$AG_NAME"; then
        printf '\n'
        read -r -p "以下核心库已完成还原：${newly_restored_ag_dbs[*]}，是否立即自动设为 FULL 模式并加入 AG [${AG_NAME}]？(Y/n): " auto_add_ag
        if [[ "${auto_add_ag,,}" != n ]]; then
            for database in "${newly_restored_ag_dbs[@]}"; do
                add_database_to_ag_internal "$primary" "$database" "$AG_NAME" || return 1
            done
            sleep 2; verify_ag "$primary" "$AG_NAME"
        fi
    fi

    if ((${#newly_restored_log_dbs[@]} > 0)) && ag_exists_named "$log_primary" "$LOG_AG_NAME"; then
        printf '\n'
        read -r -p "以下日志库已完成还原：${newly_restored_log_dbs[*]}，是否立即自动设为 FULL 模式并加入 AG [${LOG_AG_NAME}]？(Y/n): " auto_add_ag
        if [[ "${auto_add_ag,,}" != n ]]; then
            for database in "${newly_restored_log_dbs[@]}"; do
                add_database_to_ag_internal "$log_primary" "$database" "$LOG_AG_NAME" || return 1
            done
            sleep 2; verify_ag "$log_primary" "$LOG_AG_NAME"
        fi
    fi
}

drop_selected_database() {
    local entry database primary ag_name ag_primary server db_id backup_answer do_backup=0 confirm_code
    local -a db_names=()
    select_databases '清理' all || return 0
    primary=$(current_ag_primary_ip) || return 1

    for entry in "${SELECTED_DATABASES[@]}"; do
        IFS='|' read -r database _ _ _ <<< "$entry"
        ag_name=$(database_ag_name "$primary" "$database") || return 1
        if [[ -n "${ag_name//[[:space:]]/}" && "$ag_name" != "$AG_NAME" && "$ag_name" != "$LOG_AG_NAME" ]]; then
            log_err "数据库 $database 属于未知 AG [$ag_name]，请在该 AG 的主节点处理。"
            return 1
        fi
        db_names+=("$database")
    done

    printf '\n警告：此操作会从所有配置节点物理删除以下数据库且不可撤销：\n'
    printf '  -> %s\n' "${db_names[@]}"
    read -r -p '删除前是否先对已存在的数据库创建安全备份？(y=先备份 / n=跳过备份，默认 n): ' backup_answer
    [[ "${backup_answer,,}" == y ]] && do_backup=1

    confirm_code=$( ((${#db_names[@]} == 1)) && printf 'DROP-DATABASE-%s' "${db_names[0]}" || printf 'DROP-DATABASES' )
    confirm_exact "$confirm_code" "确认删除以上 ${#db_names[@]} 个数据库" || return 0

    for database in "${db_names[@]}"; do
        db_id=$(sql_ident "$database") || return 1
        ag_name=$(database_ag_name "$primary" "$database") || return 1
        if [[ -n "${ag_name//[[:space:]]/}" ]]; then
            ag_primary=$(resolve_ag_primary_ip "$ag_name") || return 1
            ((do_backup == 1)) && { backup_database_safety "$ag_primary" "$database" || return 1; }
            sql_run_text "$ag_primary" "ALTER AVAILABILITY GROUP $(sql_ident "$ag_name") REMOVE DATABASE $db_id;" || return 1
        elif ((do_backup == 1)); then
            for server in "${DK_NODE_IPS[@]}"; do backup_database_safety "$server" "$database" || return 1; done
        fi
        for server in "${DK_NODE_IPS[@]}"; do
            log_info "正在清理节点 $server 上的数据库 [$database]..."
            drop_database_everywhere "$database" "$server" || return 1
        done
        log_info "数据库 $database 已从所有配置节点清理。"
    done
}

register_secondary_node() {
    local ip hostname ex_ip ex_name ex_role action resume_ans matched=0
    printf '\n当前已登记节点清单 (%s)：\n' "$NODES_FILE"
    column -t -s $'\t' "$NODES_FILE" 2>/dev/null || cat "$NODES_FILE"
    printf '\n  [1] 登记全新从节点并自动加入 Swarm 部署容器\n  [2] 继续部署/修复清单中尚未就绪的节点（续跑 install.sh）\n  [0] 取消返回\n'
    read -r -p '请选择操作 [1/2/0] (默认 1): ' action
    case "${action:-1}" in
        0) return 0 ;;
        2)
            log_info '正在启动幂等安装/校验流程，将自动检测并仅部署未就绪节点...'
            cleanup_menu; trap - EXIT; exec 9>&-; exec /bin/bash "$DK_DIR/install.sh"
            ;;
        1) ;;
        *) log_err '无效选择。'; return 1 ;;
    esac

    read -r -p '新从节点 hostname（例如 mssql-3）: ' hostname
    [[ "$hostname" =~ ^[A-Za-z0-9-]{1,63}$ ]] || { log_err 'hostname 格式无效。'; return 1; }
    read -r -p '新从节点内网 IPv4: ' ip
    is_valid_ipv4 "$ip" || { log_err 'IPv4 地址无效。'; return 1; }

    while IFS=$'\t' read -r ex_ip ex_name ex_role || [[ -n "$ex_ip" ]]; do
        [[ -z "$ex_ip" || "$ex_ip" == \#* ]] && continue
        if [[ "$ex_ip" == "$ip" && "$ex_name" == "$hostname" && "$ex_role" == 'SECONDARY' ]]; then
            matched=1; break
        fi
        [[ "$ex_ip" == "$ip" ]] && { log_err "该 IP 已登记为其他节点：$ex_name ($ex_ip, $ex_role)。"; return 1; }
        [[ "$ex_name" == "$hostname" ]] && { log_err "该 hostname 已登记为其他节点：$ex_name ($ex_ip, $ex_role)。"; return 1; }
    done < "$NODES_FILE"

    if ((matched == 1)); then
        log_warn "节点 $hostname ($ip) 已在节点清单中（可能上次取消或部署中断）。"
        read -r -p "是否直接继续部署/修复 $hostname ($ip)？(Y/n): " resume_ans
        [[ "${resume_ans,,}" == n ]] && return 0
        log_info '正在启动幂等安装/校验流程...'
        cleanup_menu; trap - EXIT; exec 9>&-; exec /bin/bash "$DK_DIR/install.sh"
    fi

    confirm_exact "REGISTER-$hostname" "登记新节点 $hostname ($ip)，后续会自动加入 Swarm 并部署 SQL 容器" || return 0
    printf '%s\t%s\tSECONDARY\n' "$ip" "$hostname" >> "$NODES_FILE"
    chmod 600 "$NODES_FILE"
    log_info '节点已登记。现在启动幂等安装/校验流程。'
    cleanup_menu; trap - EXIT; exec 9>&-; exec /bin/bash "$DK_DIR/install.sh"
}

manual_failover() {
    local primary host hostname idx ready nodes_tmp rep_mode choice
    local -a sync_indices=()
    primary=$(current_ag_primary_ip) || return 1
    ag_exists_named "$primary" "$AG_NAME" || { log_err "AG [$AG_NAME] 尚未创建。"; return 1; }

    printf '\n可无损切换的 AG [%s] 同步从副本（异步副本不支持无损计划切换）：\n' "$AG_NAME"
    for idx in "${!DK_NODE_IPS[@]}"; do
        [[ "${DK_NODE_IPS[$idx]}" == "$primary" ]] && continue
        hostname=${DK_NODE_NAMES[$idx]}
        rep_mode=$(sql_query "$primary" master \
            "SET NOCOUNT ON; SELECT ar.availability_mode_desc FROM sys.availability_replicas AS ar JOIN sys.availability_groups AS ag ON ag.group_id=ar.group_id WHERE ag.name=$(sql_literal "$AG_NAME") AND ar.replica_server_name=$(sql_literal "$hostname");" 2>/dev/null || true)
        rep_mode=${rep_mode//[[:space:]]/}
        if [[ "$rep_mode" == 'SYNCHRONOUS_COMMIT' ]]; then
            sync_indices+=("$idx")
            printf '  [%d] %s (%s) [SYNCHRONOUS_COMMIT]\n' "${#sync_indices[@]}" "$hostname" "${DK_NODE_IPS[$idx]}"
        elif [[ -n "$rep_mode" ]]; then
            printf '  [-] %s (%s) [%s - 异步模式不可用于无损切换]\n' "$hostname" "${DK_NODE_IPS[$idx]}" "$rep_mode"
        fi
    done

    ((${#sync_indices[@]} > 0)) || { log_err "AG [$AG_NAME] 当前没有可用的 SYNCHRONOUS_COMMIT 同步从副本。"; return 1; }
    read -r -p '选择目标同步副本编号 (输入 0 取消): ' choice
    [[ "$choice" == 0 ]] && return 0
    [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#sync_indices[@]})) || { log_err '编号无效。'; return 1; }
    idx=${sync_indices[$((choice - 1))]}
    host=${DK_NODE_IPS[$idx]}; hostname=${DK_NODE_NAMES[$idx]}

    ready=$(sql_query "$host" master "SET NOCOUNT ON;
SELECT CASE WHEN EXISTS (
 SELECT 1 FROM sys.dm_hadr_availability_replica_states AS ars
 JOIN sys.availability_replicas AS ar ON ar.replica_id=ars.replica_id
 JOIN sys.availability_groups AS ag ON ag.group_id=ar.group_id
 WHERE ars.is_local=1 AND ars.role_desc='SECONDARY' AND ars.synchronization_health_desc='HEALTHY'
   AND ar.availability_mode_desc='SYNCHRONOUS_COMMIT' AND ag.name=$(sql_literal "$AG_NAME")
) AND NOT EXISTS (
 SELECT 1 FROM sys.dm_hadr_database_replica_states AS drs
 JOIN sys.availability_replicas AS ar ON ar.replica_id=drs.replica_id
 JOIN sys.availability_groups AS ag ON ag.group_id=ar.group_id
 WHERE drs.is_local=1 AND ag.name=$(sql_literal "$AG_NAME") AND drs.synchronization_state_desc <> 'SYNCHRONIZED'
) THEN 1 ELSE 0 END;") || return 1
    [[ "${ready//[[:space:]]/}" == 1 ]] || { log_err "$hostname 未确认所有 AG 数据库同步健康；拒绝执行计划切换。"; return 1; }
    confirm_exact "FAILOVER-$hostname" "将在同步副本 $hostname 上执行 AG [$AG_NAME] 手动切换" || return 0
    sql_run_text "$host" "ALTER AVAILABILITY GROUP $(sql_ident "$AG_NAME") FAILOVER;" || return 1
    nodes_tmp=$(mktemp "$STATE_DIR/tmp/nodes.XXXXXX")
    chmod 600 "$nodes_tmp"
    for idx in "${!DK_NODE_IPS[@]}"; do
        if [[ "${DK_NODE_IPS[$idx]}" == "$host" ]]; then
            printf '%s\t%s\tPRIMARY\n' "${DK_NODE_IPS[$idx]}" "${DK_NODE_NAMES[$idx]}" >> "$nodes_tmp"
        elif [[ "${DK_NODE_IPS[$idx]}" == "$primary" ]]; then
            printf '%s\t%s\tSECONDARY\n' "${DK_NODE_IPS[$idx]}" "${DK_NODE_NAMES[$idx]}" >> "$nodes_tmp"
        else
            printf '%s\t%s\t%s\n' "${DK_NODE_IPS[$idx]}" "${DK_NODE_NAMES[$idx]}" "${DK_NODE_ROLES[$idx]}" >> "$nodes_tmp"
        fi
    done
    mv -- "$nodes_tmp" "$NODES_FILE"
    chmod 600 "$NODES_FILE"
    load_nodes
    log_info "AG [$AG_NAME] 主副本已切换为 $hostname，节点清单已更新。"
}

uninstall_node() {
    local idx host hostname attached ag_check ag_p leave_swarm
    printf '配置节点：\n'
    for idx in "${!DK_NODE_IPS[@]}"; do
        printf '  [%d] %s (%s, %s)\n' "$((idx + 1))" "${DK_NODE_NAMES[$idx]}" "${DK_NODE_IPS[$idx]}" "${DK_NODE_ROLES[$idx]}"
    done
    read -r -p '选择要移除 SQL Server 容器的节点编号: ' idx
    [[ "$idx" =~ ^[0-9]+$ ]] || { log_err '编号无效。'; return 1; }
    idx=$((idx - 1))
    [[ $idx -ge 0 && $idx -lt ${#DK_NODE_IPS[@]} ]] || { log_err '节点编号越界。'; return 1; }
    host=${DK_NODE_IPS[$idx]}; hostname=${DK_NODE_NAMES[$idx]}

    for ag_check in "$AG_NAME" "$LOG_AG_NAME"; do
        if ag_exists_anywhere "$ag_check"; then
            ag_p=$(resolve_ag_primary_ip "$ag_check") || return 1
            attached=$(sql_query "$ag_p" master \
                "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.availability_replicas WHERE group_id=(SELECT group_id FROM sys.availability_groups WHERE name=$(sql_literal "$ag_check")) AND replica_server_name=$(sql_literal "$hostname")) THEN 1 ELSE 0 END;") || return 1
            [[ "${attached//[[:space:]]/}" == 1 ]] && { log_err "节点 $hostname 仍登记在 AG [$ag_check] 中；请先移除副本，再移除容器。"; return 1; }
        fi
    done
    printf '%s\n' '此操作仅停止并删除 SQL Server 容器，不删除 /data、/nas、/log 或数据库文件。'
    confirm_exact "UNINSTALL-$hostname" "确认移除 $hostname 上的 SQL Server 容器" || return 0
    ssh_run "$host" "if [ -d '$DOCKER_COMPOSE_DIR' ]; then cd '$DOCKER_COMPOSE_DIR' && (docker compose down || docker-compose down || true); fi; docker rm -f '$DOCKER_CONTAINER_NAME' 2>/dev/null || true"
    read -r -p "是否同时让 $hostname 退出 Docker Swarm 集群？(y/N): " leave_swarm
    if [[ "${leave_swarm,,}" == y ]]; then
        ssh_run "$host" 'docker swarm leave --force 2>/dev/null || true'
    fi
    log_warn '宿主机数据库文件和配置目录已保留；后续重新部署前请先完成备份与状态核查。'
}

check_ag_cert_expiry() {
    local idx host name cert_out min_days warn_flag=0
    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        printf '\n===== %s (%s) AG 端点证书状态 =====\n' "$name" "$host"
        cert_out=$(sql_query_table "$host" master "SET NOCOUNT ON;
SELECT
    e.name AS EndpointName,
    e.state_desc AS State,
    ISNULL(c.name, '-') AS CertName,
    ISNULL(CONVERT(VARCHAR(10), c.start_date, 23), '-') AS StartDate,
    ISNULL(CONVERT(VARCHAR(10), c.expiry_date, 23), '-') AS ExpiryDate,
    CASE WHEN c.expiry_date IS NULL THEN -1 ELSE DATEDIFF(DAY, GETDATE(), c.expiry_date) END AS DaysLeft
FROM sys.database_mirroring_endpoints AS e
LEFT JOIN sys.certificates AS c ON e.certificate_id = c.certificate_id
ORDER BY e.name;") || { log_err "查询节点 $name ($host) 证书信息失败。"; return 1; }

        if [[ $(printf '%s\n' "$cert_out" | wc -l) -gt 2 ]]; then
            printf '%s\n' "$cert_out" | format_sql_table
            min_days=$(sql_query "$host" master "SET NOCOUNT ON;
SELECT ISNULL(MIN(DATEDIFF(DAY, GETDATE(), c.expiry_date)), 999999)
FROM sys.database_mirroring_endpoints AS e
JOIN sys.certificates AS c ON e.certificate_id = c.certificate_id
WHERE e.name = $(sql_literal "$AG_ENDPOINT_NAME");" 2>/dev/null || echo 999999)
            min_days=${min_days//[[:space:]]/}
            if [[ "$min_days" =~ ^-?[0-9]+$ ]] && ((min_days < 90)); then
                log_warn "节点 $name ($host) 的 AG 端点证书仅剩 ${min_days} 天到期，建议立即执行菜单 [17] 在线延期！"
                warn_flag=1
            fi
        else
            printf '(当前节点尚未创建 HADR 镜像端点)\n'
        fi
    done
    ((warn_flag == 0)) && log_info '所有节点 AG 端点证书均在有效期内。' || true
}

rotate_ag_certificate() {
    local primary primary_name expiry_date today_str old_cert new_cert
    local cert_password_literal login_password_literal
    local idx host name ep_exists cert_exists cert_file key_file drop_old
    local -a old_certs=()

    get_ag_secrets || return 1
    primary=$(current_ag_primary_ip) || return 1
    primary_name=''
    for idx in "${!DK_NODE_IPS[@]}"; do
        [[ "${DK_NODE_IPS[$idx]}" == "$primary" ]] && { primary_name=${DK_NODE_NAMES[$idx]}; break; }
    done
    [[ -n "$primary_name" ]] || { log_err '无法定位主节点 hostname。'; return 1; }

    # 1. 先展示当前所有节点证书状态，并确认全节点在线且已建好镜像端点
    check_ag_cert_expiry || return 1
    log_info '正在对所有节点执行证书轮换前连通性与端点预检...'
    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        ep_exists=$(sql_query "$host" master "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.endpoints WHERE name = $(sql_literal "$AG_ENDPOINT_NAME")) THEN 1 ELSE 0 END;") || {
            log_err "节点 $name ($host) 无法连接，为防止集群证书不一致已中止延期。"
            return 1
        }
        [[ "${ep_exists//[[:space:]]/}" == 1 ]] || {
            log_err "节点 $name ($host) 尚未创建端点 [$AG_ENDPOINT_NAME]，请先执行 [1] 创建 AG。"
            return 1
        }
    done

    # 2. 输入目标到期日期（默认 20991231）
    today_str=$(date +%Y%m%d)
    while true; do
        read -r -p '请输入新证书到期日期 YYYYMMDD（直接回车默认 20991231，输入 q 取消）: ' expiry_date
        [[ "${expiry_date,,}" == q ]] && return 0
        expiry_date=${expiry_date:-20991231}
        if [[ ! "$expiry_date" =~ ^[0-9]{8}$ ]] || ! date -d "$expiry_date" +%Y%m%d >/dev/null 2>&1; then
            log_warn '日期格式无效，请输入 8 位合法日期（例如 20991231）。'
            continue
        fi
        if ((10#$expiry_date <= 10#$today_str || 10#$expiry_date > 20991231)); then
            log_warn "到期日期必须晚于今天 (${today_str}) 且不超过 20991231。"
            continue
        fi
        break
    done

    # 3. 查询当前主节点旧证书名，并生成不冲突的新证书名
    old_cert=$(sql_query "$primary" master "SET NOCOUNT ON;
SELECT ISNULL(c.name, N'')
FROM sys.database_mirroring_endpoints AS e
JOIN sys.certificates AS c ON e.certificate_id = c.certificate_id
WHERE e.name = $(sql_literal "$AG_ENDPOINT_NAME");") || return 1
    old_cert=${old_cert//[[:space:]]/}

    new_cert="ag_certificate_docker_${expiry_date}"
    for host in "${DK_NODE_IPS[@]}"; do
        cert_exists=$(sql_query "$host" master "SET NOCOUNT ON; SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.certificates WHERE name = $(sql_literal "$new_cert")) THEN 1 ELSE 0 END;") || return 1
        if [[ "${cert_exists//[[:space:]]/}" == 1 ]]; then
            new_cert="ag_certificate_docker_${expiry_date}_$(date -u +%H%M%S)"
            break
        fi
    done

    printf '\n即将执行的 AG 证书在线延期/轮换计划：\n'
    printf '  主节点     ：%s (%s)\n' "$primary_name" "$primary"
    printf '  涉及节点   ：%s\n' "${DK_NODE_NAMES[*]}"
    printf '  当前证书   ：%s\n' "${old_cert:-无}"
    printf '  新证书名称 ：%s\n' "$new_cert"
    printf '  新到期日期 ：%s\n\n' "$expiry_date"
    confirm_exact 'ROTATE-AG-CERT' "确认在线轮换所有节点的 AG 端点证书至 ${expiry_date}" || return 0

    cert_password_literal=$(sql_literal "$CERT_PASSWORD")
    login_password_literal=$(sql_literal "$AG_LOGIN_PASSWORD")

    # 4. 在所有节点准备证书目录，在主节点创建并导出新证书
    for host in "${DK_NODE_IPS[@]}"; do
        ssh_run "$host" "install -d -o '$MSSQL_UID' -g '$MSSQL_GID' -m 0750 '$AG_CERT_HOST_DIR' && rm -f -- '$AG_CERT_HOST_DIR/$new_cert.cert' '$AG_CERT_HOST_DIR/$new_cert.key'" || return 1
    done

    log_info "1/4 在主节点 $primary_name ($primary) 创建并导出新证书 [$new_cert] (到期: ${expiry_date})..."
    sql_run_text "$primary" "SET NOCOUNT ON;
USE [master];
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = $cert_password_literal;
IF SUSER_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE LOGIN [$AG_LOGIN_NAME] WITH PASSWORD = $login_password_literal, CHECK_POLICY = OFF;
IF DATABASE_PRINCIPAL_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE USER [$AG_LOGIN_NAME] FOR LOGIN [$AG_LOGIN_NAME];
CREATE CERTIFICATE $(sql_ident "$new_cert") AUTHORIZATION [$AG_LOGIN_NAME]
    WITH SUBJECT = N'$AG_NAME HADR certificate ${expiry_date}', EXPIRY_DATE = '$expiry_date';
BACKUP CERTIFICATE $(sql_ident "$new_cert")
TO FILE = N'$AG_CERT_CONTAINER_DIR/$new_cert.cert'
WITH PRIVATE KEY (FILE = N'$AG_CERT_CONTAINER_DIR/$new_cert.key', ENCRYPTION BY PASSWORD = $cert_password_literal);" || return 1

    # 5. 分发并导入到所有从节点（任意节点失败则立即中止，不影响现有端点）
    cert_file=$(mktemp "$DK_RUN_TMP/${new_cert}.XXXXXX.cert")
    key_file=$(mktemp "$DK_RUN_TMP/${new_cert}.XXXXXX.key")
    chmod 600 "$cert_file" "$key_file"
    scp_from "$primary" "$AG_CERT_HOST_DIR/$new_cert.cert" "$cert_file" || { rm -f -- "$cert_file" "$key_file"; return 1; }
    scp_from "$primary" "$AG_CERT_HOST_DIR/$new_cert.key" "$key_file" || { rm -f -- "$cert_file" "$key_file"; return 1; }

    log_info '2/4 将新证书分发并导入到所有从节点（尚未切换端点）...'
    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        [[ "$host" == "$primary" ]] && continue

        scp_to "$host" "$cert_file" "$AG_CERT_HOST_DIR/$new_cert.cert" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        scp_to "$host" "$key_file" "$AG_CERT_HOST_DIR/$new_cert.key" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        ssh_run "$host" "chown '${MSSQL_UID}:${MSSQL_GID}' '$AG_CERT_HOST_DIR/$new_cert.cert' '$AG_CERT_HOST_DIR/$new_cert.key' && chmod 600 '$AG_CERT_HOST_DIR/$new_cert.cert' '$AG_CERT_HOST_DIR/$new_cert.key'" || { rm -f -- "$cert_file" "$key_file"; return 1; }

        sql_run_text "$host" "SET NOCOUNT ON;
USE [master];
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = $cert_password_literal;
IF SUSER_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE LOGIN [$AG_LOGIN_NAME] WITH PASSWORD = $login_password_literal, CHECK_POLICY = OFF;
IF DATABASE_PRINCIPAL_ID(N'$AG_LOGIN_NAME') IS NULL
    CREATE USER [$AG_LOGIN_NAME] FOR LOGIN [$AG_LOGIN_NAME];
CREATE CERTIFICATE $(sql_ident "$new_cert") AUTHORIZATION [$AG_LOGIN_NAME]
    FROM FILE = N'$AG_CERT_CONTAINER_DIR/$new_cert.cert'
    WITH PRIVATE KEY (FILE = N'$AG_CERT_CONTAINER_DIR/$new_cert.key', DECRYPTION BY PASSWORD = $cert_password_literal);" || { rm -f -- "$cert_file" "$key_file"; return 1; }
        log_info "  [OK] $name ($host) 已导入新证书 [$new_cert]。"
    done
    rm -f -- "$cert_file" "$key_file"

    # 6. 全部节点导入成功后，统一在线切换镜像端点认证证书
    log_info "3/4 在所有节点切换端点 [$AG_ENDPOINT_NAME] 使用新证书 [$new_cert]..."
    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        sql_run_text "$host" "SET NOCOUNT ON;
USE [master];
ALTER ENDPOINT [$AG_ENDPOINT_NAME]
    FOR DATA_MIRRORING (AUTHENTICATION = CERTIFICATE $(sql_ident "$new_cert"));
GRANT CONNECT ON ENDPOINT::[$AG_ENDPOINT_NAME] TO [$AG_LOGIN_NAME];" || return 1
        log_info "  [OK] $name ($host) 端点认证证书已切换。"
    done

    # 7. 持久化新证书名到 state/ag_secrets.env，并清理各节点磁盘上的证书导出文件
    AG_CERT_NAME=$new_cert
    save_ag_secrets "$CERT_PASSWORD" "$AG_LOGIN_PASSWORD" "$AG_CERT_NAME"
    for host in "${DK_NODE_IPS[@]}"; do
        ssh_run "$host" "rm -f -- '$AG_CERT_HOST_DIR/$new_cert.cert' '$AG_CERT_HOST_DIR/$new_cert.key'" 2>/dev/null || true
    done

    log_info '4/4 等待 3 秒后复核证书到期时间与 AG 同步状态...'
    sleep 3
    check_ag_cert_expiry || true
    show_status || true

    # 8. 可选清理旧证书
    if [[ -n "$old_cert" && "$old_cert" != "$new_cert" ]]; then
        printf '\n'
        read -r -p "新证书已生效，是否从所有节点删除旧证书 [$old_cert]？(Y/n): " drop_old
        if [[ "${drop_old,,}" != n ]]; then
            for idx in "${!DK_NODE_IPS[@]}"; do
                host=${DK_NODE_IPS[$idx]}
                name=${DK_NODE_NAMES[$idx]}
                sql_run_text "$host" "SET NOCOUNT ON;
USE [master];
IF EXISTS (SELECT 1 FROM sys.certificates WHERE name = $(sql_literal "$old_cert"))
   AND NOT EXISTS (
       SELECT 1 FROM sys.database_mirroring_endpoints AS e
       JOIN sys.certificates AS c ON e.certificate_id = c.certificate_id
       WHERE c.name = $(sql_literal "$old_cert")
   )
    DROP CERTIFICATE $(sql_ident "$old_cert");" || log_warn "清理 $name ($host) 旧证书 [$old_cert] 失败，可稍后手动删除。"
            done
            log_info "旧证书 [$old_cert] 已从所有节点清理。"
        fi
    fi
}

main_menu() {
    local choice
    while true; do
        printf '\n========== Docker SQL Server 2019 AG 运维 ==========\n'
        printf '%s\n' \
            '  [1] 创建/续跑 AG 并加入配置中的副本（支持 ClusterAG / LogAG）' \
            '  [2] 添加 AG 副本（支持同步/异步模式选择）' \
            '  [3] 将数据库加入 AG（支持单选/多选/全选）' \
            '  [4] 将数据库移出 AG（支持单选/多选/全选）' \
            '  [5] 移除 AG 副本（自动清理从节点孤儿 AG）' \
            '  [6] 删除 AG' \
            '  [7] 还原数据库（智能分发，本机缺失自动传输，支持单选/多选/全选）' \
            '  [8] 清理数据库（强力清理，支持单选/多选/全选）' \
            '  [9] 创建用户并同步登录/授权' \
            ' [10] 删除用户和登录名' \
            ' [11] 验证 AG 与 Swarm 集群状态' \
            ' [12] 手动计划切换（仅同步且健康时）' \
            ' [13] 登记并部署新从节点（自动加入 Swarm，支持中断续跑）' \
            ' [14] 移除节点 SQL Server 容器（保留数据）' \
            ' [15] 修改 AG 副本同步模式（同步 <-> 异步）' \
            ' [16] 查询 AG 证书到期时间' \
            ' [17] 自动延期/轮换 AG 证书（默认延至 2099-12-31）' \
            '  [0] 退出'

        read -r -p '选择操作: ' choice
        case "$choice" in
            1) create_ag || log_warn '操作未完成，请检查日志后重试。' ;;
            2) add_replica_menu || log_warn '副本操作未完成，请检查日志后重试。' ;;
            3) manage_database_ag add || log_warn '数据库加入 AG 未完成。' ;;
            4) manage_database_ag remove || log_warn '数据库移出 AG 未完成。' ;;
            5) remove_replica || log_warn '移除副本未完成。' ;;
            6) drop_ag || log_warn '删除 AG 未完成。' ;;
            7) restore_selected_database || log_warn '数据库还原未完成。' ;;
            8) drop_selected_database || log_warn '数据库清理未完成。' ;;
            9) create_user_and_grant || log_warn '用户创建/授权未完成。' ;;
            10) drop_user_and_login || log_warn '用户删除未完成。' ;;
            11) show_status || log_warn '状态检查未完成。' ;;
            12) manual_failover || log_warn '计划切换未完成。' ;;
            13) register_secondary_node || log_warn '新节点登记未完成。' ;;
            14) uninstall_node || log_warn '移除容器未完成。' ;;
            15) modify_replica_sync_mode || log_warn '同步模式修改未完成。' ;;
            16) check_ag_cert_expiry || log_warn '证书到期时间查询未完成。' ;;
            17) rotate_ag_certificate || log_warn '证书延期/轮换未完成。' ;;
            0) unset SA_PASS CERT_PASSWORD AG_LOGIN_PASSWORD; exit 0 ;;
            *) log_warn '无效选择。' ;;
        esac
    done
}

if [[ ! -s "$NODES_FILE" ]]; then
    log_err "没有 Docker 节点清单。请先运行：sudo bash $DK_DIR/install.sh"
    exit 1
fi
load_nodes
find_sqlcmd
load_sa_credentials
if [[ "${DK_AUTO_CREATE_AG:-0}" == 1 ]]; then
    unset DK_AUTO_CREATE_AG
    log_info "开始自动创建/校验 AG [$AG_NAME]..."
    create_ag auto || log_warn '自动创建 AG 未完成，已进入运维菜单，请检查状态后重试。'
fi
main_menu