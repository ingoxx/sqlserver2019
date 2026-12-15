#!/usr/bin/env bash
set -Eeuo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
init_logging install

BM_SETUP_ENV_FILE=''
BM_HANDOFF_FILE=''
BM_INSTALL_INDICES=()
cleanup_install() {
    unset SA_PASS MSSQL_PID_INPUT
    [[ -z "${BM_SETUP_ENV_FILE:-}" ]] || rm -f -- "$BM_SETUP_ENV_FILE"
    [[ -z "${BM_HANDOFF_FILE:-}" ]] || rm -f -- "$BM_HANDOFF_FILE"
}
trap cleanup_install EXIT

require_controller() {
    [[ $EUID -eq 0 ]] || {
        log_err '请使用 sudo 运行裸机部署入口，以便安装 SQL 命令行工具。'
        return 1
    }
    validate_baremetal_config || return 1
    . /etc/os-release
    [[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 20.04 ]] || {
        log_err '部署控制端也需要运行 Ubuntu 20.04。'
        return 1
    }
}

ensure_control_sqlcmd() {
    if find_sqlcmd >/dev/null 2>&1; then return 0; fi
    log_info '控制端未安装 sqlcmd，正在安装 Microsoft SQL 命令行工具。'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends curl ca-certificates gnupg apt-transport-https
    install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://packages.microsoft.com/keys/microsoft.asc \
        | gpg --dearmor --yes -o /usr/share/keyrings/microsoft-prod.gpg
    printf '%s\n' \
        'deb [arch=amd64 signed-by=/usr/share/keyrings/microsoft-prod.gpg] https://packages.microsoft.com/ubuntu/20.04/prod focal main' \
        > /etc/apt/sources.list.d/mssql-prod.list
    apt-get update
    ACCEPT_EULA=Y apt-get install -y --no-install-recommends mssql-tools18 unixodbc-dev
    find_sqlcmd
}

collect_nodes() {
    local primary secondary answer
    if [[ -s "$NODES_FILE" ]]; then
        printf '\n当前节点清单 (%s)：\n' "$NODES_FILE"
        column -t -s $'\t' "$NODES_FILE" 2>/dev/null || cat "$NODES_FILE"
        read -r -p '重用以上裸机节点清单？(y/n): ' answer
        [[ "${answer,,}" == y ]] || {
            log_err "请先备份并移走 $NODES_FILE，再重新登记，避免误覆盖现有集群。"
            return 1
        }
        load_nodes
        return
    fi

    while true; do
        read -r -p '请输入主节点内网 IPv4 地址: ' primary
        is_valid_ipv4 "$primary" && break
        log_warn '主节点 IP 格式无效。'
    done
    while true; do
        read -r -p '请输入同步从节点内网 IPv4 地址: ' secondary
        is_valid_ipv4 "$secondary" && [[ "$secondary" != "$primary" ]] && break
        log_warn '从节点 IP 无效或与主节点重复。'
    done

    mkdir -p "$(dirname -- "$NODES_FILE")"
    (
        umask 077
        printf '%s\t%s\tPRIMARY\n%s\t%s\tSECONDARY\n' \
            "$primary" 'mssql-1' "$secondary" 'mssql-2' > "$NODES_FILE"
    )
    chmod 600 "$NODES_FILE"
    load_nodes
}

configure_and_test_ssh() {
    local input_key idx host name role failed retry
    while true; do
        printf '\n当前默认 SSH 私钥路径：%s\n' "$SSH_KEY"
        read -r -p "请输入 SSH 私钥路径 (直接回车使用默认路径): " input_key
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
            for idx in "${!BM_NODE_IPS[@]}"; do
                host=${BM_NODE_IPS[$idx]}
                name=${BM_NODE_NAMES[$idx]}
                role=${BM_NODE_ROLES[$idx]}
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

# 返回值说明：2 = 独立挂载点(已挂载)，1 = 目录已存在(同样视为通过)，0 = 目录不存在
probe_node_mounts() {
    local host=$1
    ssh_run "$host" "check_dir() { if mountpoint -q \"\$1\"; then echo 2; elif test -d \"\$1\"; then echo 1; else echo 0; fi; }; printf '%s\t%s\t%s\t%s\n' \"\$(check_dir '$DATA_MOUNT')\" \"\$(check_dir '$LOG_MOUNT')\" \"\$(check_dir '$BACKUP_MOUNT')\" \"\$(check_dir '$EXTRA_LOG_MOUNT')\""
}

format_mount_state() {
    case "${1:-0}" in
        2) printf '已挂载' ;;
        1) printf '目录已存在' ;;
        *) printf '未就绪' ;;
    esac
}

print_mount_status_table() {
    local idx host name role status d_ok l_ok b_ok e_ok
    local d_str b_str e_str
    printf '\n当前各节点目录/磁盘挂载状态（已挂载或目录存在均视为通过）：\n'
    printf '  %-4s %-16s %-10s %-10s %-14s %-14s %-14s\n' \
        '编号' '内网IP' '主机名' '角色' "DATA($DATA_MOUNT)" "NAS($BACKUP_MOUNT)" "LOG($EXTRA_LOG_MOUNT)"
    for idx in "${!BM_NODE_IPS[@]}"; do
        host=${BM_NODE_IPS[$idx]}
        name=${BM_NODE_NAMES[$idx]}
        role=${BM_NODE_ROLES[$idx]}
        if status=$(probe_node_mounts "$host" 2>/dev/null); then
            IFS=$'\t' read -r d_ok l_ok b_ok e_ok <<< "$status"
            if ((d_ok >= 1 && l_ok >= 1)); then
                d_str=$(format_mount_state "$d_ok")
            else
                d_str='未就绪'
            fi
            b_str=$(format_mount_state "$b_ok")
            e_str=$(format_mount_state "$e_ok")
        else
            d_str='探测失败'
            b_str='探测失败'
            e_str='探测失败'
        fi
        printf '  [%-1d]  %-16s %-10s %-10s %-14s %-14s %-14s\n' \
            "$((idx + 1))" "$host" "$name" "$role" "$d_str" "$b_str" "$e_str"
    done
    printf '\n'
}

mount_disk_menu() {
    local choice idx host name
    while true; do
        print_mount_status_table
        printf '  [0] 挂载操作完成，返回继续检查并部署\n'
        read -r -p '请选择需要执行磁盘挂载的节点编号 (输入 0 返回): ' choice
        if [[ "$choice" == 0 ]]; then
            return 0
        fi
        if [[ ! "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > ${#BM_NODE_IPS[@]})); then
            log_warn '节点编号无效，请重新输入。'
            continue
        fi

        idx=$((choice - 1))
        host=${BM_NODE_IPS[$idx]}
        name=${BM_NODE_NAMES[$idx]}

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
        printf '全部挂载完成后，输入 exit 退出远端终端即可返回此处继续选择下一台节点。\n'
        printf '================================================================\n\n'

        ssh_interactive "$host" || true
        log_info "已从 $name ($host) 远端终端返回。"
    done
}

ensure_node_mounts() {
    local answer idx host name role status d_ok l_ok b_ok e_ok first_pass=1
    local -a missing_items=()

    log_info "正在自动远端检测各节点 ${DATA_MOUNT}、${BACKUP_MOUNT}（及从节点 ${EXTRA_LOG_MOUNT}）目录与挂载状态..."
    while true; do
        missing_items=()
        for idx in "${!BM_NODE_IPS[@]}"; do
            host=${BM_NODE_IPS[$idx]}
            name=${BM_NODE_NAMES[$idx]}
            role=${BM_NODE_ROLES[$idx]}
            if ! status=$(probe_node_mounts "$host"); then
                log_err "无法探测节点 $name ($host) 目录/挂载状态。"
                return 1
            fi
            IFS=$'\t' read -r d_ok l_ok b_ok e_ok <<< "$status"
            ((d_ok >= 1)) || missing_items+=("$name($host):$DATA_MOUNT")
            [[ "$LOG_MOUNT" == "$DATA_MOUNT" ]] || ((l_ok >= 1)) || missing_items+=("$name($host):$LOG_MOUNT")
            ((b_ok >= 1)) || missing_items+=("$name($host):$BACKUP_MOUNT")
            if [[ "$role" == 'SECONDARY' ]] && ((e_ok < 1)); then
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
            if [[ "${answer,,}" == n ]]; then
                return 1
            fi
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
        printf '%s\n' '# BEGIN BAREMETAL SQL NODES'
        for idx in "${!BM_NODE_IPS[@]}"; do
            printf '%s\t%s\n' "${BM_NODE_IPS[$idx]}" "${BM_NODE_NAMES[$idx]}"
        done
        printf '%s\n' '# END BAREMETAL SQL NODES'
    } > "$block"

    for host in "${BM_NODE_IPS[@]}"; do
        remote_block="/tmp/bm-hosts-$$-${RANDOM}"
        scp_to "$host" "$block" "$remote_block"
        ssh_run "$host" "set -e; if [ ! -e /etc/hosts.baremetal-backup ]; then cp -a /etc/hosts /etc/hosts.baremetal-backup; fi; tmp=\$(mktemp /etc/hosts.XXXXXX); awk '/^# BEGIN BAREMETAL SQL NODES$/ {skip=1; next} /^# END BAREMETAL SQL NODES$/ {skip=0; next} !skip {print}' /etc/hosts > \"\$tmp\"; cat '$remote_block' >> \"\$tmp\"; cat \"\$tmp\" > /etc/hosts; rm -f \"\$tmp\" '$remote_block'"
    done
    rm -f -- "$block"
}

check_node_prerequisites() {
    local host
    for host in "${BM_NODE_IPS[@]}"; do
        log_info "检查 $host 的 Ubuntu 20.04 与必需目录..."
        ssh_run "$host" "test \"\$(. /etc/os-release; printf '%s' \"\$VERSION_ID\")\" = 20.04 && test -d '$DATA_MOUNT' && test -d '$LOG_MOUNT' && test -d '$BACKUP_MOUNT'" || {
            log_err "$host 未通过检查。请核实 Ubuntu 20.04 版本，以及 $DATA_MOUNT、$LOG_MOUNT 和 $BACKUP_MOUNT 目录/挂载。"
            return 1
        }
    done
}

check_tcp_port() {
    local host=$1 port=$2
    timeout 5 bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1
}

probe_node_sql_status() {
    local host=$1
    ssh_run "$host" "bash -s -- '$DATA_DIR' '$LOG_DIR' '$BACKUP_DIR' '$SQL_MEMORY_LIMIT_MB' '$SQL_PORT'" <<'REMOTE_EOF'
data_dir=$1
log_dir=$2
backup_dir=$3
sql_mem=$4
sql_port=$5

read_setting() {
    local section=${1%%.*} key=${1#*.}
    [[ -f /var/opt/mssql/mssql.conf ]] || return 0
    awk -F'=' -v sec="[$section]" -v k="$key" '
        $0 ~ "^[[:space:]]*\\[.*\\][[:space:]]*$" {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
            in_sec = (tolower($0) == tolower(sec))
            next
        }
        in_sec {
            lhs = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
            if (tolower(lhs) == tolower(k)) {
                rhs = substr($0, index($0, "=") + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
                print rhs
                exit
            }
        }
    ' /var/opt/mssql/mssql.conf
}

if ! dpkg-query -W -f='${Status}' mssql-server 2>/dev/null | grep -q 'install ok installed'; then
    printf 'NOT_INSTALLED\n'
    exit 0
fi
if ! systemctl is-active --quiet mssql-server; then
    printf 'NOT_ACTIVE\n'
    exit 0
fi
if [[ "$(read_setting filelocation.defaultdatadir)" != "$data_dir" ]] \
    || [[ "$(read_setting filelocation.defaultlogdir)" != "$log_dir" ]] \
    || [[ "$(read_setting filelocation.defaultbackupdir)" != "$backup_dir" ]] \
    || [[ "$(read_setting filelocation.masterdatafile)" != "$data_dir/master.mdf" ]] \
    || [[ "$(read_setting filelocation.masterlogfile)" != "$log_dir/mastlog.ldf" ]] \
    || [[ "$(read_setting hadr.hadrenabled)" != '1' ]] \
    || { [[ "$(read_setting sqlagent.enabled)" != 'true' && "$(read_setting sqlagent.enabled)" != '1' ]]; } \
    || { ((10#$sql_mem > 0)) && [[ "$(read_setting memory.memorylimitmb)" != "$sql_mem" ]]; } \
    || [[ ! -f "$data_dir/master.mdf" || ! -f "$log_dir/mastlog.ldf" ]]; then
    printf 'CONFIG_MISMATCH\n'
    exit 0
fi
if ! ss -tln 2>/dev/null | grep -Eq "(:${sql_port})[[:space:]]"; then
    printf 'PORT_NOT_LISTENING\n'
    exit 0
fi
printf 'OK\n'
REMOTE_EOF
}

inspect_nodes_sql_status() {
    local idx host name role status status_text action_text
    BM_INSTALL_INDICES=()

    log_info "正在自动检测各节点 SQL Server 2019 状态及 ${SQL_PORT} 端口连通性..."
    printf '\n各节点 SQL Server 状态检测结果：\n'
    printf '  %-4s %-16s %-10s %-10s %-24s %-16s\n' \
        '编号' '内网IP' '主机名' '角色' '检测状态' '处理策略'

    for idx in "${!BM_NODE_IPS[@]}"; do
        host=${BM_NODE_IPS[$idx]}
        name=${BM_NODE_NAMES[$idx]}
        role=${BM_NODE_ROLES[$idx]}
        status=$(probe_node_sql_status "$host" 2>/dev/null || printf 'SSH_ERROR')
        status=${status//[[:space:]]/}

        if [[ "$status" == 'OK' ]]; then
            if ! check_tcp_port "$host" "$SQL_PORT"; then
                status='PORT_UNREACHABLE'
            fi
        fi

        case "$status" in
            OK)
                status_text="已就绪 (${SQL_PORT} 端口连通)"
                action_text='跳过部署'
                ;;
            NOT_INSTALLED)
                status_text='未安装 SQL Server'
                action_text='需要部署'
                BM_INSTALL_INDICES+=("$idx")
                ;;
            NOT_ACTIVE)
                status_text='服务未运行'
                action_text='需要修复/部署'
                BM_INSTALL_INDICES+=("$idx")
                ;;
            CONFIG_MISMATCH)
                status_text='配置与目标方案不一致'
                action_text='需要收敛/部署'
                BM_INSTALL_INDICES+=("$idx")
                ;;
            PORT_NOT_LISTENING)
                status_text="本机未监听 ${SQL_PORT} 端口"
                action_text='需要修复/部署'
                BM_INSTALL_INDICES+=("$idx")
                ;;
            PORT_UNREACHABLE)
                status_text="控制端无法连通 ${SQL_PORT}"
                action_text='需要修复/部署'
                BM_INSTALL_INDICES+=("$idx")
                ;;
            *)
                status_text='远端检测失败'
                action_text='需要修复/部署'
                BM_INSTALL_INDICES+=("$idx")
                ;;
        esac

        printf '  [%-1d]  %-16s %-10s %-10s %-24s %-16s\n' \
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

    read -r -s -p '输入 MSSQL_PID（版本名或产品密钥，如 Evaluation / Developer / Enterprise；不会回显或保存）: ' pid
    printf '\n'
    [[ -n "$pid" ]] || { log_err 'MSSQL_PID 不能为空。'; return 1; }
    MSSQL_PID_INPUT=$pid
    unset pid
}

install_nodes() {
    local host name role token remote_env remote_script setup_env
    local idx

    mkdir -p -m 700 "$STATE_DIR"
    setup_env=$(mktemp /run/bm-setup.XXXXXX)
    BM_SETUP_ENV_FILE=$setup_env
    chmod 600 "$setup_env"
    printf 'ACCEPT_EULA=Y\nMSSQL_PID=%q\nMSSQL_SA_PASSWORD=%q\n' \
        "$MSSQL_PID_INPUT" "$SA_PASS" > "$setup_env"

    log_info '同步各节点 /etc/hosts 主机名解析...'
    sync_hosts_files

    for idx in "${BM_INSTALL_INDICES[@]}"; do
        host=${BM_NODE_IPS[$idx]}
        name=${BM_NODE_NAMES[$idx]}
        role=${BM_NODE_ROLES[$idx]}
        token="$$-${RANDOM}-${idx}"
        remote_env="/run/bm-setup-${token}.env"
        remote_script="/tmp/bm-install-${token}.sh"

        log_info "在 $name ($host, $role) 部署或修复 SQL Server 2019..."
        scp_to "$host" "$BM_DIR/remote_install.sh" "$remote_script"
        scp_to "$host" "$setup_env" "$remote_env"
        ssh_run "$host" "trap 'rm -f -- \"$remote_script\" \"$remote_env\"' EXIT; chmod 600 '$remote_env'; chmod 700 '$remote_script'; bash '$remote_script' '$remote_env' '$name' '$DATA_DIR' '$LOG_DIR' '$BACKUP_DIR' '$DUMP_DIR' '$ERRORLOG_FILE' '$DATA_MOUNT' '$BACKUP_MOUNT' '$LOG_MOUNT' '$SQL_MEMORY_LIMIT_MB'"
    done

    rm -f -- "$setup_env"
    BM_SETUP_ENV_FILE=''
    unset MSSQL_PID_INPUT

    log_info '验证所有节点的 SQL Server 服务和 sa 连接...'
    for host in "${BM_NODE_IPS[@]}"; do
        sql_run_text "$host" "SET NOCOUNT ON; SELECT @@SERVERNAME AS ServerName, @@VERSION AS SqlVersion;"
    done
}

main() {
    local auto_ag handoff_file idx pending_desc=''
    require_controller || exit 1
    ensure_control_sqlcmd || exit 1
    mkdir -p -m 700 "$STATE_DIR"
    exec 8>"$STATE_DIR/cluster.lock"
    chmod 600 "$STATE_DIR/cluster.lock"
    flock -n 8 || { log_err '另一个裸机安装/运维会话正在执行；为避免并发变更已退出。'; exit 1; }

    collect_nodes || exit 1
    configure_and_test_ssh || exit 1
    ensure_node_mounts || exit 1
    check_node_prerequisites || exit 1
    inspect_nodes_sql_status || exit 1

    if ((${#BM_INSTALL_INDICES[@]} == 0)); then
        log_info "所有节点的 SQL Server 2019 均已就绪且 ${SQL_PORT} 端口连通，跳过安装确认与部署步骤。"
        log_info '同步各节点 /etc/hosts 主机名解析...'
        sync_hosts_files
        read -r -p "是否自动创建/检查 AG [${AG_NAME}]？(Y/n): " auto_ag
        if [[ "${auto_ag,,}" != n ]]; then
            export BM_AUTO_CREATE_AG=1
        else
            export BM_AUTO_CREATE_AG=0
        fi
        trap - EXIT
        exec 8>&-
        log_info '即将进入裸机 AG 运维菜单。'
        exec /bin/bash "$BM_DIR/menu.sh"
    fi

    for idx in "${BM_INSTALL_INDICES[@]}"; do
        if [[ -n "$pending_desc" ]]; then pending_desc+=', '; fi
        pending_desc+="${BM_NODE_NAMES[$idx]}(${BM_NODE_IPS[$idx]})"
    done

    printf '节点清单：\n'
    column -t -s $'\t' "$NODES_FILE" 2>/dev/null || cat "$NODES_FILE"
    printf '\n本次待部署/修复节点：%s\nSSH 私钥：%s\n数据目录：%s\n事务日志目录：%s\n备份目录：%s\n非AG库日志目录：%s\nSQL 内存上限(MB)：%s\n' \
        "$pending_desc" "$SSH_KEY" "$DATA_DIR" "$LOG_DIR" "$BACKUP_DIR" "$EXTRA_LOG_MOUNT" "$SQL_MEMORY_LIMIT_MB"
    if ! confirm_exact 'INSTALL-BAREMETAL' "确认部署/修复以上异常 SQL Server 2019 节点 ($pending_desc)"; then
        log_warn '已取消，没有向节点安装软件。'
        exit 0
    fi

    collect_setup_secrets || exit 1
    install_nodes

    read -r -p "SQL Server 节点部署完成，是否自动创建/检查 AG [${AG_NAME}]？(Y/n): " auto_ag
    handoff_file=$(mktemp /run/bm-handoff.XXXXXX)
    BM_HANDOFF_FILE=$handoff_file
    chmod 600 "$handoff_file"
    printf 'SA_PASS=%q\n' "$SA_PASS" > "$handoff_file"
    export BM_SA_HANDOFF_FILE=$handoff_file
    if [[ "${auto_ag,,}" != n ]]; then
        export BM_AUTO_CREATE_AG=1
    else
        export BM_AUTO_CREATE_AG=0
    fi

    unset SA_PASS
    BM_HANDOFF_FILE=''
    trap - EXIT
    exec 8>&-
    log_info '即将进入裸机 AG 运维菜单。'
    exec /bin/bash "$BM_DIR/menu.sh"
}

main "$@"