#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    echo '[ERROR] 远端安装脚本必须由 root 执行。' >&2
    exit 1
fi

setup_file=${1:?setup environment file required}
hostname=${2:?hostname required}
data_dir=${3:?data directory required}
log_dir=${4:?log directory required}
backup_dir=${5:?backup directory required}
dump_dir=${6:?dump directory required}
errorlog_file=${7:?errorlog path required}
data_mount=${8:?data mount required}
backup_mount=${9:?backup mount required}
log_mount=${10:?log mount required}
sql_memory_limit_mb=${11:-0}
[[ "$sql_memory_limit_mb" == 0 || "$sql_memory_limit_mb" =~ ^[1-9][0-9]*$ ]] || {
    echo '[ERROR] SQL 内存上限必须为 0 或不带前导零的正整数。' >&2
    exit 1
}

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

dump_sql_errorlogs() {
    local f
    for f in "$errorlog_file" /var/opt/mssql/log/errorlog; do
        if [[ -f "$f" ]]; then
            echo "===== $f (last 50 lines) =====" >&2
            tail -n 50 "$f" | tr -d '\r' >&2 || true
        fi
    done
    echo "===== journalctl -u mssql-server (last 40 lines) =====" >&2
    journalctl -u mssql-server -a -n 40 --no-pager | tr -d '\r' >&2 || true
}

# 将已挂载或已创建的 /data、/nas、/log 及所有 SQL 子目录统一授权给 mssql:mssql
authorize_sql_directories() {
    local d curr
    # 如果 errorlog_file 被误创建成了目录（mkdir -p /data/mssql/log/errorlog），必须先删掉该目录，否则 SQL Server 无法创建同名日志文件
    if [[ -d "$errorlog_file" ]]; then
        echo "[WARN] 检测到 $errorlog_file 被误创建为目录，正在自动清理以便 SQL Server 创建日志文件..." >&2
        rm -rf -- "$errorlog_file"
    fi

    install -d -o mssql -g mssql -m 0750 \
        /var/opt/mssql /var/opt/mssql/data /var/opt/mssql/log \
        "$(dirname -- "$data_dir")" "$(dirname -- "$log_dir")" "$(dirname -- "$dump_dir")" \
        "$data_dir" "$log_dir" "$backup_dir" "$dump_dir" "$(dirname -- "$errorlog_file")"

    # 确保所有祖先父目录对 mssql 用户具备 rx 穿越权限
    for d in "$data_dir" "$log_dir" "$backup_dir" "$dump_dir" "$(dirname -- "$errorlog_file")"; do
        curr=$d
        while [[ -n "$curr" && "$curr" != "/" ]]; do
            chmod a+rx "$curr" 2>/dev/null || true
            curr=$(dirname -- "$curr")
        done
    done

    for d in "$data_mount" "$log_mount" "$backup_mount" /log; do
        if [[ -d "$d" ]]; then
            chown -R -L mssql:mssql "$d"
            chmod 0755 "$d"
        fi
    done
    chown -R -L mssql:mssql \
        /var/opt/mssql \
        "$(dirname -- "$data_dir")" "$(dirname -- "$log_dir")" "$(dirname -- "$dump_dir")" \
        "$data_dir" "$log_dir" "$backup_dir" "$dump_dir" "$(dirname -- "$errorlog_file")"
    chmod 0750 \
        "$(dirname -- "$data_dir")" "$(dirname -- "$log_dir")" "$(dirname -- "$dump_dir")" \
        "$data_dir" "$log_dir" "$backup_dir" "$dump_dir" "$(dirname -- "$errorlog_file")"

    # 预检 mssql 用户是否能够打开/写入 errorlog_file
    if ! runuser -u mssql -- sh -c ": >> '$errorlog_file'"; then
        echo "[ERROR] mssql 用户无法写入日志文件：$errorlog_file，请检查挂载盘读写权限或 AppArmor/SELinux 状态。" >&2
        ls -ld "$data_mount" "$log_mount" "$(dirname -- "$log_dir")" "$log_dir" "$errorlog_file" >&2 || true
        exit 1
    fi
}

system_dbs_present() {
    [[ -f "$data_dir/master.mdf" \
        && -f "$log_dir/mastlog.ldf" \
        && -f "$data_dir/model.mdf" \
        && -f "$data_dir/modellog.ldf" \
        && -f "$data_dir/msdbdata.mdf" \
        && -f "$data_dir/msdblog.ldf" \
        && -f /var/opt/mssql/data/model.mdf \
        && -f /var/opt/mssql/data/modellog.ldf \
        && -f /var/opt/mssql/data/msdbdata.mdf \
        && -f /var/opt/mssql/data/msdblog.ldf ]]
}

# 将 master.mdf / mastlog.ldf 迁至目标目录，同时将 model/msdb/tempdb 在 /var/opt/mssql/data 与目标目录双份同步保留
sync_system_dbs_locations() {
    local src_file base_name
    shopt -s nullglob
    for src_file in /var/opt/mssql/data/*.mdf /var/opt/mssql/data/*.ldf /var/opt/mssql/data/*.ndf; do
        base_name=$(basename -- "$src_file")
        if [[ "$base_name" == 'master.mdf' ]]; then
            mv -f -- "$src_file" "$data_dir/master.mdf"
        elif [[ "$base_name" == 'mastlog.ldf' ]]; then
            mv -f -- "$src_file" "$log_dir/mastlog.ldf"
        else
            cp -a -f -- "$src_file" "$data_dir/$base_name"
        fi
    done
    for src_file in "$data_dir"/*.mdf "$data_dir"/*.ldf "$data_dir"/*.ndf; do
        base_name=$(basename -- "$src_file")
        [[ "$base_name" == 'master.mdf' || "$base_name" == 'mastlog.ldf' ]] && continue
        if [[ ! -f "/var/opt/mssql/data/$base_name" ]]; then
            cp -a -f -- "$src_file" "/var/opt/mssql/data/$base_name"
        fi
    done
    shopt -u nullglob
    if [[ -f "$data_dir/mastlog.ldf" && ! -f "$log_dir/mastlog.ldf" ]]; then
        mv -f -- "$data_dir/mastlog.ldf" "$log_dir/mastlog.ldf"
    fi
}

apply_target_mssql_conf() {
    /opt/mssql/bin/mssql-conf set filelocation.masterdatafile "$data_dir/master.mdf" >/dev/null
    /opt/mssql/bin/mssql-conf set filelocation.masterlogfile "$log_dir/mastlog.ldf" >/dev/null
    /opt/mssql/bin/mssql-conf set filelocation.defaultdatadir "$data_dir" >/dev/null
    /opt/mssql/bin/mssql-conf set filelocation.defaultlogdir "$log_dir" >/dev/null
    /opt/mssql/bin/mssql-conf set filelocation.defaultbackupdir "$backup_dir" >/dev/null
    /opt/mssql/bin/mssql-conf set filelocation.defaultdumpdir "$dump_dir" >/dev/null
    /opt/mssql/bin/mssql-conf set filelocation.errorlogfile "$errorlog_file" >/dev/null
    /opt/mssql/bin/mssql-conf set sqlagent.enabled true >/dev/null
    /opt/mssql/bin/mssql-conf set hadr.hadrenabled 1 >/dev/null
    if ((10#$sql_memory_limit_mb > 0)); then
        /opt/mssql/bin/mssql-conf set memory.memorylimitmb "$sql_memory_limit_mb" >/dev/null
    fi
}

initialize_fresh_system_dbs() {
    local key
    systemctl stop mssql-server 2>/dev/null || true
    for key in defaultdatadir defaultlogdir defaultbackupdir defaultdumpdir errorlogfile masterdatafile masterlogfile; do
        /opt/mssql/bin/mssql-conf unset "filelocation.$key" >/dev/null 2>&1 || true
    done

    rm -f -- \
        "$data_dir"/master.mdf "$data_dir"/mastlog.ldf \
        "$data_dir"/model*.mdf "$data_dir"/model*.ldf \
        "$data_dir"/msdb*.mdf "$data_dir"/msdb*.ldf \
        "$data_dir"/tempdb*.mdf "$data_dir"/templog*.ldf "$data_dir"/tempdb*.ndf \
        "$log_dir"/master.mdf "$log_dir"/mastlog.ldf \
        "$log_dir"/model*.mdf "$log_dir"/model*.ldf \
        "$log_dir"/msdb*.mdf "$log_dir"/msdb*.ldf \
        "$log_dir"/tempdb*.mdf "$log_dir"/templog*.ldf "$log_dir"/tempdb*.ndf
    rm -rf -- /var/opt/mssql/data/*
    authorize_sql_directories

    if ! ACCEPT_EULA=Y MSSQL_PID="$MSSQL_PID" MSSQL_SA_PASSWORD="$MSSQL_SA_PASSWORD" \
        /opt/mssql/bin/mssql-conf -n setup; then
        dump_sql_errorlogs
        echo '[ERROR] mssql-conf setup 初始化失败，请查看上方 ERRORLOG 输出。' >&2
        exit 1
    fi
    systemctl stop mssql-server
    sync_system_dbs_locations
    authorize_sql_directories
}

wait_for_sql_ready() {
    local elapsed=0
    while ((elapsed < 45)); do
        if ! systemctl is-active --quiet mssql-server; then
            return 1
        fi
        if ss -tln 2>/dev/null | grep -Eq '(:1433)[[:space:]]'; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

cleanup() { rm -f -- "$setup_file"; }
trap cleanup EXIT HUP INT TERM
[[ -r "$setup_file" ]] || { echo '[ERROR] 临时许可配置不可读。' >&2; exit 1; }
source "$setup_file"

. /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 20.04 ]] || {
    echo '[ERROR] 裸机 SQL Server 2019 脚本只针对 Ubuntu 20.04。' >&2
    exit 1
}
[[ "$(dpkg --print-architecture)" == amd64 ]] || {
    echo '[ERROR] SQL Server 2019 裸机部署要求 amd64/x86_64。' >&2
    exit 1
}
[[ "$hostname" =~ ^[A-Za-z0-9-]{1,63}$ ]] || {
    echo '[ERROR] hostname 格式无效。' >&2
    exit 1
}

cpu_count=$(nproc)
memory_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
((cpu_count >= 2)) || { echo '[ERROR] SQL Server 至少需要 2 个 CPU 核心。' >&2; exit 1; }
((memory_mb >= 2048)) || { echo '[ERROR] SQL Server 至少需要 2 GiB 内存。' >&2; exit 1; }
if ((memory_mb < 8192)); then
    echo "[WARN] 节点内存 ${memory_mb} MiB；生产负载建议预留更多内存并设置 SQL_MEMORY_LIMIT_MB。" >&2
fi

for mount_path in "$data_mount" "$log_mount" "$backup_mount"; do
    if ! mountpoint -q "$mount_path" && [[ ! -d "$mount_path" ]]; then
        echo "[ERROR] 必需挂载点或目录不存在：$mount_path；拒绝继续写入。" >&2
        exit 1
    fi
done

for mount_path in "$data_mount" "$log_mount"; do
    filesystem=$(findmnt -n -o FSTYPE --target "$mount_path" 2>/dev/null || true)
    [[ "$filesystem" == ext4 || "$filesystem" == xfs ]] || {
        echo "[ERROR] 数据/日志文件系统需为 ext4 或 XFS：$mount_path ($filesystem)。" >&2
        exit 1
    }
done

ntp_synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
case "$ntp_synced" in
    true|yes|1) ;;
    *) echo '[WARN] 系统时间尚未确认同步；建议启用并检查 NTP/chrony。' >&2 ;;
esac

# 必须在 mssql-conf setup 之前设置主机名，确保 SQL Server 初始化的 @@SERVERNAME 与 AG 节点名一致。
hostnamectl set-hostname "$hostname"

# 若节点启用了 ufw 防火墙，自动放行 SQL Server (1433) 与 HADR (5022) 端口
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 1433/tcp >/dev/null 2>&1 || true
    ufw allow 5022/tcp >/dev/null 2>&1 || true
fi

# 自动修复可能由于历史中断残留的 dpkg 未完成状态
export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a || true

pkg_installed=0
if dpkg-query -W -f='${Status}' mssql-server 2>/dev/null | grep -q 'install ok installed'; then
    pkg_installed=1
    if ! systemctl is-active --quiet mssql-server; then
        sync_system_dbs_locations
    elif [[ -f "$data_dir/model.mdf" && ! -f /var/opt/mssql/data/model.mdf ]]; then
        cp -a -f -- "$data_dir"/model*.mdf "$data_dir"/model*.ldf "$data_dir"/msdb*.mdf "$data_dir"/msdb*.ldf /var/opt/mssql/data/ 2>/dev/null || true
    fi
    authorize_sql_directories
    if systemctl is-active --quiet mssql-server \
        && ss -tln 2>/dev/null | grep -Eq '(:1433)[[:space:]]' \
        && [[ "$(read_setting filelocation.defaultdatadir)" == "$data_dir" ]] \
        && [[ "$(read_setting filelocation.defaultlogdir)" == "$log_dir" ]] \
        && [[ "$(read_setting filelocation.defaultbackupdir)" == "$backup_dir" ]] \
        && [[ "$(read_setting filelocation.masterdatafile)" == "$data_dir/master.mdf" ]] \
        && [[ "$(read_setting filelocation.masterlogfile)" == "$log_dir/mastlog.ldf" ]] \
        && [[ "$(read_setting hadr.hadrenabled)" == '1' ]] \
        && [[ "$(read_setting sqlagent.enabled)" == 'true' || "$(read_setting sqlagent.enabled)" == '1' ]] \
        && { ((10#$sql_memory_limit_mb == 0)) || [[ "$(read_setting memory.memorylimitmb)" == "$sql_memory_limit_mb" ]]; } \
        && system_dbs_present; then
        printf '[INFO] %s 已有符合裸机配置的 SQL Server 且 1433 端口正常监听，跳过安装。\n' "$hostname"
        exit 0
    fi
    printf '[INFO] %s 已安装 mssql-server，正在自动收敛并修正为目标裸机配置...\n' "$hostname"
fi

if ((pkg_installed == 0)) || ! dpkg-query -W -f='${Status}' mssql-tools18 2>/dev/null | grep -q 'install ok installed'; then
    apt-get -o DPkg::Lock::Timeout=120 -f install -y || true
    apt-get -o DPkg::Lock::Timeout=120 update
    apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends curl ca-certificates gnupg apt-transport-https
    install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://packages.microsoft.com/keys/microsoft.asc \
        | gpg --dearmor --yes -o /usr/share/keyrings/microsoft-prod.gpg
    printf '%s\n' \
        'deb [arch=amd64 signed-by=/usr/share/keyrings/microsoft-prod.gpg] https://packages.microsoft.com/ubuntu/20.04/mssql-server-2019 focal main' \
        > /etc/apt/sources.list.d/mssql-server-2019.list
    printf '%s\n' \
        'deb [arch=amd64 signed-by=/usr/share/keyrings/microsoft-prod.gpg] https://packages.microsoft.com/ubuntu/20.04/prod focal main' \
        > /etc/apt/sources.list.d/mssql-prod.list
    apt-get -o DPkg::Lock::Timeout=120 update
    ACCEPT_EULA=Y apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends mssql-server mssql-tools18 unixodbc-dev
fi

systemctl stop mssql-server 2>/dev/null || true
sync_system_dbs_locations
authorize_sql_directories

# 若系统库尚未完整初始化，执行全新默认路径初始化；若已完整（如上一轮已跑过 setup），则直接应用配置并启动
fresh_initialized=0
if ! system_dbs_present; then
    initialize_fresh_system_dbs
    fresh_initialized=1
fi

apply_target_mssql_conf
authorize_sql_directories

systemctl enable mssql-server
if ! systemctl restart mssql-server || ! wait_for_sql_ready; then
    if ((fresh_initialized == 0)); then
        echo '[WARN] 基于现有系统库文件启动未就绪，正在执行全新初始化自愈...' >&2
        initialize_fresh_system_dbs
        apply_target_mssql_conf
        authorize_sql_directories
        if ! systemctl restart mssql-server || ! wait_for_sql_ready; then
            dump_sql_errorlogs
            echo '[ERROR] mssql-server 重建初始化后仍未能在 45 秒内监听 1433 端口。' >&2
            exit 1
        fi
    else
        dump_sql_errorlogs
        echo '[ERROR] mssql-server 未能在 45 秒内正常启动并监听 1433 端口，请查看上方日志。' >&2
        exit 1
    fi
fi
unset MSSQL_SA_PASSWORD MSSQL_PID

apt-get clean
rm -rf /var/lib/apt/lists/*
printf '[INFO] %s SQL Server 裸机安装与配置完成；目录已授权，1433 端口已就绪。\n' "$hostname"