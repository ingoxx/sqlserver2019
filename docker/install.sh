#!/usr/bin/env bash
set -Eeuo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
init_logging install

DK_SETUP_ENV_FILE=''
DK_HANDOFF_FILE=''
DK_INSTALL_INDICES=()
cleanup_install() {
    unset SA_PASS MSSQL_PID_INPUT
    [[ -z "${DK_SETUP_ENV_FILE:-}" ]] || rm -f -- "$DK_SETUP_ENV_FILE"
    [[ -z "${DK_HANDOFF_FILE:-}" ]] || rm -f -- "$DK_HANDOFF_FILE"
}
trap cleanup_install EXIT

require_controller() {
    [[ $EUID -eq 0 ]] || {
        log_err '请使用 sudo 运行 Docker 集群部署入口。'
        return 1
    }
    validate_docker_config || return 1
    for cmd in ssh scp awk column; do
        command -v "$cmd" >/dev/null 2>&1 || {
            log_err "控制端缺少必需命令：$cmd"
            return 1
        }
    done
}

collect_nodes() {
    local primary secondary third add_third answer
    if [[ -s "$NODES_FILE" ]]; then
        printf '\n当前节点清单 (%s)：\n' "$NODES_FILE"
        column -t -s $'\t' "$NODES_FILE" 2>/dev/null || cat "$NODES_FILE"
        read -r -p '重用以上 Docker 节点清单？(y/n): ' answer
        [[ "${answer,,}" == y ]] || {
            log_err "请先备份并移走 $NODES_FILE，再重新登记，避免误覆盖现有集群。"
            return 1
        }
        load_nodes
        return
    fi

    printf '\n=== 节点内网 IP 配置（免网卡检测） ===\n'
    while true; do
        read -r -p '1. 请输入主副本节点 (mssql-1) 内网 IPv4 地址: ' primary
        is_valid_ipv4 "$primary" && break
        log_warn '主节点 IP 格式无效。'
    done
    while true; do
        read -r -p '2. 请输入同步从副本节点 (mssql-2) 内网 IPv4 地址: ' secondary
        is_valid_ipv4 "$secondary" && [[ "$secondary" != "$primary" ]] && break
        log_warn '从节点 IP 无效或与主节点重复。'
    done

    third=''
    read -r -p '3. 是否现在登记第 3 个异步从副本节点 (mssql-3)？(y/N): ' add_third
    if [[ "${add_third,,}" == y ]]; then
        while true; do
            read -r -p '   请输入第 3 节点 (mssql-3) 内网 IPv4 地址: ' third
            is_valid_ipv4 "$third" && [[ "$third" != "$primary" && "$third" != "$secondary" ]] && break
            log_warn '第 3 节点 IP 无效或与已有节点重复。'
        done
    fi

    mkdir -p "$(dirname -- "$NODES_FILE")"
    (
        umask 077
        printf '%s\t%s\tPRIMARY\n%s\t%s\tSECONDARY\n' \
            "$primary" 'mssql-1' "$secondary" 'mssql-2' > "$NODES_FILE"
        if [[ -n "$third" ]]; then
            printf '%s\t%s\tSECONDARY\n' "$third" 'mssql-3' >> "$NODES_FILE"
        fi
    )
    chmod 600 "$NODES_FILE"
    load_nodes
}

configure_and_test_ssh() {
    local input_key idx host name role failed retry
    while true; do
        printf '\n当前默认 SSH 私钥路径：%s\n' "$SSH_KEY"
        read -r -p '请输入主从节点免密 SSH 私钥绝对路径 (直接回车使用默认路径): ' input_key
        if [[ -n "$input_key" ]]; then
            if [[ "$input_key" == "~/"* ]]; then
                input_key="$HOME/${input_key#~/}"
            fi
            SSH_KEY=$input_key
        fi

        if [[ ! -f "$SSH_KEY" ]]; then
            log_warn "SSH 私钥文件不存在：$SSH_KEY，请重新输入。"
            continue
        fi
        chmod 600 "$SSH_KEY"
        save_ssh_config

        while true; do
            failed=0
            log_info "开始测试所有节点内网 IP 的 SSH 免密连接（用户：$SSH_USER，端口：$SSH_PORT）..."
            for idx in "${!DK_NODE_IPS[@]}"; do
                host=${DK_NODE_IPS[$idx]}
                name=${DK_NODE_NAMES[$idx]}
                role=${DK_NODE_ROLES[$idx]}
                if ssh_test "$host"; then
                    log_info "  [OK]   $name ($host, $role) SSH 免密连接正常 (root)。"
                else
                    log_err  "  [FAIL] $name ($host, $role) SSH 免密连接失败，或无法以 root 执行。"
                    failed=1
                fi
            done

            if ((failed == 0)); then
                log_info '所有节点内网 IP SSH 免密连接测试全部通过！'
                return 0
            fi

            read -r -p '部分节点 SSH 测试失败：[r]重试当前密钥 / [k]重新输入密钥路径 / [q]退出排查 (默认 k): ' retry
            case "${retry,,}" in
                r) continue ;;
                q) return 1 ;;
                k|'') break ;;
                *) log_warn '无效输入，请重新选择。' ;;
            esac
        done
    done
}

# 返回值：2=独立挂载点(已挂载)，1=目录已存在(同样视为通过)，0=目录不存在；同时返回权限校验位
probe_node_mounts() {
    local host=$1
    ssh_run "$host" "bash -s -- '$DATA_MOUNT' '$LOG_MOUNT' '$BACKUP_MOUNT' '$EXTRA_LOG_MOUNT' '$MSSQL_UID'" <<'REMOTE_EOF'
check_dir() {
    local d=$1 uid=$2 st=0 perm_ok=0
    if mountpoint -q "$d" 2>/dev/null; then
        st=2
    elif [[ -d "$d" ]]; then
        st=1
    else
        st=0
    fi
    if [[ -d "$d" ]]; then
        local owner perm
        owner=$(stat -c '%u' "$d" 2>/dev/null || echo '')
        perm=$(stat -c '%a' "$d" 2>/dev/null || echo '')
        if [[ "$owner" == "$uid" || "$perm" == '777' || "$perm" == '755' ]]; then
            perm_ok=1
        fi
    fi
    printf '%s:%s' "$st" "$perm_ok"
}
printf '%s\t%s\t%s\t%s\n' \
    "$(check_dir "$1" "$5")" \
    "$(check_dir "$2" "$5")" \
    "$(check_dir "$3" "$5")" \
    "$(check_dir "$4" "$5")"
REMOTE_EOF
}

format_mount_state() {
    local state=${1%%:*} perm=${1##*:}
    case "$state" in
        2) [[ "$perm" == 1 ]] && printf '已挂载(权限OK)' || printf '已挂载(待授权)' ;;
        1) [[ "$perm" == 1 ]] && printf '目录存在(权限OK)' || printf '目录存在(待授权)' ;;
        *) printf '未就绪' ;;
    esac
}

print_mount_status_table() {
    local idx host name role status d_raw l_raw b_raw e_raw
    local d_str b_str e_str
    printf '\n当前各节点目录/磁盘挂载状态（已挂载或目录存在均视为通过，部署阶段会自动授权 UID %s）：\n' "$MSSQL_UID"
    printf '  %-4s %-16s %-10s %-10s %-18s %-18s %-18s\n' \
        '编号' '内网IP' '主机名' '角色' "DATA($DATA_MOUNT)" "NAS($BACKUP_MOUNT)" "LOG($EXTRA_LOG_MOUNT)"
    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        role=${DK_NODE_ROLES[$idx]}
        if status=$(probe_node_mounts "$host" 2>/dev/null); then
            IFS=$'\t' read -r d_raw l_raw b_raw e_raw <<< "$status"
            if (( ${d_raw%%:*} >= 1 && ${l_raw%%:*} >= 1 )); then
                d_str=$(format_mount_state "$d_raw")
            else
                d_str='未就绪'
            fi
            b_str=$(format_mount_state "$b_raw")
            e_str=$(format_mount_state "$e_raw")
        else
            d_str='探测失败'
            b_str='探测失败'
            e_str='探测失败'
        fi
        printf '  [%-1d]  %-16s %-10s %-10s %-18s %-18s %-18s\n' \
            "$((idx + 1))" "$host" "$name" "$role" "$d_str" "$b_str" "$e_str"
    done
    printf '\n'
}

mount_disk_menu() {
    local choice idx host name
    while true; do
        print_mount_status_table
        printf '  [0] 挂载操作完成，返回自动复检并继续部署\n'
        read -r -p '请选择需要 SSH 登录挂载磁盘的节点编号 (输入 0 返回): ' choice
        if [[ "$choice" == 0 ]]; then
            return 0
        fi
        if [[ ! "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > ${#DK_NODE_IPS[@]})); then
            log_warn '节点编号无效，请重新输入。'
            continue
        fi

        idx=$((choice - 1))
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}

        if [[ ! -f "$MOUNT_DISK_SCRIPT" ]]; then
            log_err "未找到本地磁盘挂载脚本：$MOUNT_DISK_SCRIPT"
            read -r -p '请将 mount_disk.sh 放置到上述路径后按回车重试（或输入 q 退出）: ' choice
            [[ "${choice,,}" == q ]] && return 1
            continue
        fi

        log_info "正在将 $MOUNT_DISK_SCRIPT 上传到 $name ($host):/tmp/mount_disk.sh ..."
        scp_to "$host" "$MOUNT_DISK_SCRIPT" '/tmp/mount_disk.sh' || {
            log_err "上传 mount_disk.sh 到 $host 失败。"
            continue
        }
        ssh_run "$host" 'chmod 700 /tmp/mount_disk.sh' || {
            log_err "设置 $host:/tmp/mount_disk.sh 权限失败。"
            continue
        }

        printf '\n================================================================\n'
        printf '已连接目标节点 %s (%s)，挂载脚本位于 /tmp/mount_disk.sh\n' "$name" "$host"
        printf '请在远端终端运行：\n    bash /tmp/mount_disk.sh\n'
        printf '全部挂载/目录创建完成后，输入 exit 退出远端终端，脚本将自动复检！\n'
        printf '================================================================\n\n'

        ssh_interactive "$host" || true
        log_info "已从 $name ($host) 远端终端返回，正在刷新挂载状态..."
    done
}

ensure_node_mounts() {
    local answer idx host name role status d_raw l_raw b_raw e_raw first_pass=1
    local -a missing_items=()

    log_info "正在自动远端检测各节点 ${DATA_MOUNT}、${BACKUP_MOUNT}（及从节点 ${EXTRA_LOG_MOUNT}）目录与挂载状态..."
    while true; do
        missing_items=()
        for idx in "${!DK_NODE_IPS[@]}"; do
            host=${DK_NODE_IPS[$idx]}
            name=${DK_NODE_NAMES[$idx]}
            role=${DK_NODE_ROLES[$idx]}
            if ! status=$(probe_node_mounts "$host"); then
                log_err "无法探测节点 $name ($host) 目录/挂载状态。"
                return 1
            fi
            IFS=$'\t' read -r d_raw l_raw b_raw e_raw <<< "$status"
            (( ${d_raw%%:*} >= 1 )) || missing_items+=("$name($host):$DATA_MOUNT")
            [[ "$LOG_MOUNT" == "$DATA_MOUNT" ]] || (( ${l_raw%%:*} >= 1 )) || missing_items+=("$name($host):$LOG_MOUNT")
            (( ${b_raw%%:*} >= 1 )) || missing_items+=("$name($host):$BACKUP_MOUNT")
            if [[ "$role" == 'SECONDARY' ]] && (( ${e_raw%%:*} < 1 )); then
                missing_items+=("$name($host):$EXTRA_LOG_MOUNT")
            fi
        done

        if ((${#missing_items[@]} == 0)); then
            print_mount_status_table
            log_info '所有节点目录/挂载自动检测通过。'
            return 0
        fi

        log_warn "自动检测发现以下节点尚未挂载或不存在目录：${missing_items[*]}"
        if ((first_pass == 0)); then
            read -r -p '仍有节点未完成挂载/目录创建，是否继续进入挂载菜单处理？(y=继续挂载 / n=中止部署，默认 y): ' answer
            [[ "${answer,,}" == n ]] && return 1
        fi
        first_pass=0
        mount_disk_menu || return 1
    done
}

sync_hosts_files() {
    local host idx block remote_block
    mkdir -p -m 700 "$STATE_DIR/tmp"
    block=$(mktemp "$STATE_DIR/tmp/hosts.XXXXXX")
    chmod 600 "$block"
    {
        printf '%s\n' '# BEGIN DOCKER SQL NODES'
        for idx in "${!DK_NODE_IPS[@]}"; do
            printf '%s\t%s\n' "${DK_NODE_IPS[$idx]}" "${DK_NODE_NAMES[$idx]}"
        done
        printf '%s\n' '# END DOCKER SQL NODES'
    } > "$block"

    for host in "${DK_NODE_IPS[@]}"; do
        remote_block="/tmp/dk-hosts-$$-${RANDOM}"
        scp_to "$host" "$block" "$remote_block"
        ssh_run "$host" "set -e; if [ ! -e /etc/hosts.docker-mssql-backup ]; then cp -a /etc/hosts /etc/hosts.docker-mssql-backup; fi; tmp=\$(mktemp /etc/hosts.XXXXXX); awk '/^# BEGIN DOCKER SQL NODES$/ {skip=1; next} /^# END DOCKER SQL NODES$/ {skip=0; next} !skip {print}' /etc/hosts > \"\$tmp\"; cat '$remote_block' >> \"\$tmp\"; cat \"\$tmp\" > /etc/hosts; rm -f \"\$tmp\" '$remote_block'"
    done
    rm -f -- "$block"
}

check_tcp_port() {
    local host=$1 port=$2
    timeout 5 bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1
}

probe_node_docker_status() {
    local host=$1
    ssh_run "$host" "bash -s -- '$DOCKER_CONTAINER_NAME' '$SWARM_NETWORK' '$SQL_PORT'" <<'REMOTE_EOF'
cname=$1
snet=$2
sport=$3

if ! command -v docker >/dev/null 2>&1; then
    printf 'NO_DOCKER\n'; exit 0
fi
if ! systemctl is-active --quiet docker 2>/dev/null && ! docker info >/dev/null 2>&1; then
    printf 'DOCKER_DOWN\n'; exit 0
fi
swarm_state=$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || echo 'inactive')
if [[ "$swarm_state" != 'active' ]]; then
    printf 'NO_SWARM\n'; exit 0
fi
c_running=$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || echo 'missing')
if [[ "$c_running" != 'true' ]]; then
    printf 'CONTAINER_NOT_RUNNING\n'; exit 0
fi
if ! docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$cname" 2>/dev/null | grep -qw "$snet"; then
    printf 'NETWORK_MISMATCH\n'; exit 0
fi
if ! ss -tln 2>/dev/null | grep -Eq "(:${sport})[[:space:]]"; then
    printf 'PORT_NOT_LISTENING\n'; exit 0
fi
printf 'OK\n'
REMOTE_EOF
}

inspect_nodes_docker_status() {
    local idx host name role status status_text action_text
    DK_INSTALL_INDICES=()

    log_info "正在自动检测各节点 Docker、Swarm 及 SQL Server 容器状态..."
    printf '\n各节点 Docker SQL Server 状态检测结果：\n'
    printf '  %-4s %-16s %-10s %-10s %-26s %-16s\n' \
        '编号' '内网IP' '主机名' '角色' '检测状态' '处理策略'

    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        role=${DK_NODE_ROLES[$idx]}
        status=$(probe_node_docker_status "$host" 2>/dev/null || printf 'SSH_ERROR')
        status=${status//[[:space:]]/}

        if [[ "$status" == 'OK' ]]; then
            if ! check_tcp_port "$host" "$SQL_PORT"; then
                status='PORT_UNREACHABLE'
            fi
        fi

        case "$status" in
            OK)
                status_text="已就绪 (Swarm+容器+端口OK)"
                action_text='跳过部署'
                ;;
            NO_DOCKER)
                status_text='未安装 Docker'
                action_text='安装Docker+部署'
                DK_INSTALL_INDICES+=("$idx")
                ;;
            DOCKER_DOWN)
                status_text='Docker 服务未运行'
                action_text='修复Docker+部署'
                DK_INSTALL_INDICES+=("$idx")
                ;;
            NO_SWARM)
                status_text='未加入 Docker Swarm'
                action_text='自动入群+部署'
                DK_INSTALL_INDICES+=("$idx")
                ;;
            CONTAINER_NOT_RUNNING)
                status_text='SQL 容器未运行'
                action_text='拉起容器'
                DK_INSTALL_INDICES+=("$idx")
                ;;
            NETWORK_MISMATCH)
                status_text="未接入网络 [$SWARM_NETWORK]"
                action_text='重建编排接入'
                DK_INSTALL_INDICES+=("$idx")
                ;;
            PORT_NOT_LISTENING|PORT_UNREACHABLE)
                status_text="端口 ${SQL_PORT} 不可达"
                action_text='修复/重建容器'
                DK_INSTALL_INDICES+=("$idx")
                ;;
            *)
                status_text='远端检测失败'
                action_text='需要修复/部署'
                DK_INSTALL_INDICES+=("$idx")
                ;;
        esac

        printf '  [%-1d]  %-16s %-10s %-10s %-26s %-16s\n' \
            "$((idx + 1))" "$host" "$name" "$role" "$status_text" "$action_text"
    done
    printf '\n'
}

collect_setup_secrets() {
    local first second pid
    while true; do
        read -r -s -p '输入 SQL Server sa 密码（至少 8 位，且满足复杂度策略）: ' first
        printf '\n'
        read -r -s -p '再次输入 sa 密码: ' second
        printf '\n'
        if [[ "$first" != "$second" ]] || ! password_policy_ok "$first"; then
            log_warn '密码不一致或不符合 SQL Server 密码策略，请重试。'
            unset first second
            continue
        fi
        SA_PASS=$first
        unset first second
        break
    done

    read -r -s -p '输入 MSSQL_PID（如 Evaluation / Developer / Enterprise / 产品密钥；不会回显或保存）: ' pid
    printf '\n'
    [[ -n "$pid" ]] || { log_err 'MSSQL_PID 不能为空。'; return 1; }
    MSSQL_PID_INPUT=$pid
    unset pid
}

build_extra_hosts_arg() {
    local idx pairs=''
    for idx in "${!DK_NODE_IPS[@]}"; do
        [[ -n "$pairs" ]] && pairs+=','
        pairs+="${DK_NODE_NAMES[$idx]}:${DK_NODE_IPS[$idx]}"
    done
    printf '%s' "$pairs"
}

install_nodes() {
    local host name role token remote_env remote_script setup_env extra_hosts
    local idx

    mkdir -p -m 700 "$STATE_DIR"
    setup_env=$(mktemp /run/dk-setup.XXXXXX)
    DK_SETUP_ENV_FILE=$setup_env
    chmod 600 "$setup_env"
    printf 'ACCEPT_EULA=Y\nMSSQL_PID=%q\nMSSQL_SA_PASSWORD=%q\n' \
        "$MSSQL_PID_INPUT" "$SA_PASS" > "$setup_env"

    log_info '1/4 同步各节点 /etc/hosts 主机名解析...'
    sync_hosts_files

    log_info '2/4 检查并在所有节点安装 Docker 基础环境与防火墙规则...'
    for idx in "${!DK_NODE_IPS[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        token="$$-${RANDOM}-${idx}"
        remote_script="/tmp/dk-install-${token}.sh"
        scp_to "$host" "$DK_DIR/remote_install.sh" "$remote_script"
        ssh_run "$host" "trap 'rm -f -- \"$remote_script\"' EXIT; chmod 700 '$remote_script'; bash '$remote_script' install_docker '$name' '$DATA_MOUNT' '$LOG_MOUNT' '$BACKUP_MOUNT' '$SQL_PORT' '$HADR_PORT'"
    done

    log_info '3/4 自动组建 Docker Swarm 集群并将所有从副本加入 Overlay 网络...'
    ensure_docker_swarm || return 1

    log_info '4/4 在待部署节点启动 SQL Server 2019 容器...'
    extra_hosts=$(build_extra_hosts_arg)
    for idx in "${DK_INSTALL_INDICES[@]}"; do
        host=${DK_NODE_IPS[$idx]}
        name=${DK_NODE_NAMES[$idx]}
        role=${DK_NODE_ROLES[$idx]}
        token="$$-${RANDOM}-deploy-${idx}"
        remote_env="/run/dk-setup-${token}.env"
        remote_script="/tmp/dk-deploy-${token}.sh"

        log_info "在 $name ($host, $role) 部署/启动 SQL Server 2019 容器..."
        scp_to "$host" "$DK_DIR/remote_install.sh" "$remote_script"
        scp_to "$host" "$setup_env" "$remote_env"
        ssh_run "$host" "trap 'rm -f -- \"$remote_script\" \"$remote_env\"' EXIT; chmod 600 '$remote_env'; chmod 700 '$remote_script'; bash '$remote_script' deploy_mssql '$remote_env' '$name' '$DOCKER_IMAGE' '$DOCKER_CONTAINER_NAME' '$DOCKER_COMPOSE_DIR' '$SWARM_NETWORK' '$DATA_DIR' '$LOG_DIR' '$SECRETS_DIR' '$CERTS_DIR' '$MSSQL_CONF_FILE' '$BACKUP_DIR' '$DUMP_DIR' '$ERRORLOG_FILE' '$DATA_MOUNT' '$BACKUP_MOUNT' '$LOG_MOUNT' '$EXTRA_LOG_MOUNT' '$SQL_PORT' '$HADR_PORT' '$SQL_MEMORY_LIMIT_MB' '$MSSQL_UID' '$MSSQL_GID' '$DOCKER_TZ' '$extra_hosts'"
    done

    rm -f -- "$setup_env"
    DK_SETUP_ENV_FILE=''
    unset MSSQL_PID_INPUT

    log_info '验证所有节点的 SQL Server 容器服务和 sa 连接...'
    for host in "${DK_NODE_IPS[@]}"; do
        sql_run_text "$host" "SET NOCOUNT ON; SELECT @@SERVERNAME AS ServerName, LEFT(@@VERSION, 60) AS SqlVersion;"
    done
}

main() {
    local auto_ag handoff_file idx pending_desc=''
    require_controller || exit 1
    mkdir -p -m 700 "$STATE_DIR"
    exec 8>"$STATE_DIR/cluster.lock"
    chmod 600 "$STATE_DIR/cluster.lock"
    flock -n 8 || { log_err '另一个 Docker 安装/运维会话正在执行；为避免并发变更已退出。'; exit 1; }

    collect_nodes || exit 1
    configure_and_test_ssh || exit 1
    ensure_node_mounts || exit 1
    inspect_nodes_docker_status || exit 1

    if ((${#DK_INSTALL_INDICES[@]} == 0)); then
        log_info "所有节点的 Docker Swarm 与 SQL Server 2019 容器均已就绪且 ${SQL_PORT} 端口连通，跳过部署步骤。"
        log_info '同步各节点 /etc/hosts 主机名解析...'
        sync_hosts_files
        read -r -p "是否自动创建/检查 AG [${AG_NAME}]？(Y/n): " auto_ag
        if [[ "${auto_ag,,}" != n ]]; then
            export DK_AUTO_CREATE_AG=1
        else
            export DK_AUTO_CREATE_AG=0
        fi
        trap - EXIT
        exec 8>&-
        log_info '即将进入 Docker SQL Server AG 运维菜单。'
        exec /bin/bash "$DK_DIR/menu.sh"
    fi

    for idx in "${DK_INSTALL_INDICES[@]}"; do
        if [[ -n "$pending_desc" ]]; then pending_desc+=', '; fi
        pending_desc+="${DK_NODE_NAMES[$idx]}(${DK_NODE_IPS[$idx]})"
    done

    printf '节点清单：\n'
    column -t -s $'\t' "$NODES_FILE" 2>/dev/null || cat "$NODES_FILE"
    printf '\n本次待部署/修复节点：%s\nSSH 私钥：%s\nDocker 镜像：%s\nSwarm 网络：%s (%s)\n数据目录：%s\n事务日志目录：%s\n密钥目录：%s\n备份目录：%s\n非AG库日志目录：%s\nSQL 内存上限(MB)：%s\n' \
        "$pending_desc" "$SSH_KEY" "$DOCKER_IMAGE" "$SWARM_NETWORK" "$SWARM_SUBNET" \
        "$DATA_DIR" "$LOG_DIR" "$SECRETS_DIR" "$BACKUP_DIR" "$EXTRA_LOG_MOUNT" "$SQL_MEMORY_LIMIT_MB"
    if ! confirm_exact 'INSTALL-DOCKER' "确认部署/修复以上 Docker SQL Server 2019 节点 ($pending_desc)"; then
        log_warn '已取消，未执行节点部署。'
        exit 0
    fi

    collect_setup_secrets || exit 1
    install_nodes

    read -r -p "Docker SQL Server 节点部署完成，是否自动创建/检查 AG [${AG_NAME}]？(Y/n): " auto_ag
    handoff_file=$(mktemp /run/dk-handoff.XXXXXX)
    DK_HANDOFF_FILE=$handoff_file
    chmod 600 "$handoff_file"
    printf 'SA_PASS=%q\n' "$SA_PASS" > "$handoff_file"
    export DK_SA_HANDOFF_FILE=$handoff_file
    if [[ "${auto_ag,,}" != n ]]; then
        export DK_AUTO_CREATE_AG=1
    else
        export DK_AUTO_CREATE_AG=0
    fi

    unset SA_PASS
    DK_HANDOFF_FILE=''
    trap - EXIT
    exec 8>&-
    log_info '即将进入 Docker SQL Server AG 运维菜单。'
    exec /bin/bash "$DK_DIR/menu.sh"
}

main "$@"