#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    echo '[ERROR] 远端安装脚本必须由 root 执行。' >&2
    exit 1
fi

SETUP_FILE_TO_CLEAN=""
cleanup_deploy() {
    if [[ -n "${SETUP_FILE_TO_CLEAN:-}" ]]; then
        rm -f -- "$SETUP_FILE_TO_CLEAN"
    fi
}
trap cleanup_deploy EXIT HUP INT TERM

action=${1:?action required (install_docker|deploy_mssql)}
shift

open_firewall_ports() {
    local sql_port=$1 hadr_port=$2
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw allow "${sql_port}/tcp" >/dev/null 2>&1 || true
        ufw allow "${hadr_port}/tcp" >/dev/null 2>&1 || true
        ufw allow 2377/tcp >/dev/null 2>&1 || true
        ufw allow 7946/tcp >/dev/null 2>&1 || true
        ufw allow 7946/udp >/dev/null 2>&1 || true
        ufw allow 4789/udp >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        for p in "${sql_port}/tcp" "${hadr_port}/tcp" 2377/tcp 7946/tcp 7946/udp 4789/udp; do
            firewall-cmd --permanent --add-port="$p" >/dev/null 2>&1 || true
        done
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
}

cmd_install_docker() {
    local hostname=${1:?hostname required}
    local data_mount=${2:?data_mount required}
    local log_mount=${3:?log_mount required}
    local backup_mount=${4:?backup_mount required}
    local sql_port=${5:-1433}
    local hadr_port=${6:-5022}

    local arch cpu_count memory_mb mount_path filesystem ntp_synced
    arch=$(uname -m)
    [[ "$arch" == 'x86_64' || "$arch" == 'amd64' ]] || {
        echo "[ERROR] SQL Server 2019 容器要求 x86_64/amd64 架构，当前为：$arch" >&2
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

    hostnamectl set-hostname "$hostname" 2>/dev/null || hostname "$hostname"
    open_firewall_ports "$sql_port" "$hadr_port"

    if ! command -v docker >/dev/null 2>&1; then
        echo "[INFO] 节点 $hostname 未安装 Docker，正在自动安装 Docker CE..."
        export DEBIAN_FRONTEND=noninteractive
        if command -v apt-get >/dev/null 2>&1; then
            local os_id codename arch_deb
            os_id=$(. /etc/os-release && printf '%s' "${ID:-ubuntu}")
            codename=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-focal}")
            arch_deb=$(dpkg --print-architecture)

            dpkg --configure -a || true
            apt-get -o DPkg::Lock::Timeout=120 update
            apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends curl ca-certificates gnupg
            install -m 0755 -d /etc/apt/keyrings
            curl -fsSL "https://download.docker.com/linux/${os_id}/gpg" -o /etc/apt/keyrings/docker.asc
            chmod a+r /etc/apt/keyrings/docker.asc
            printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
                "$arch_deb" "$os_id" "$codename" > /etc/apt/sources.list.d/docker.list
            apt-get -o DPkg::Lock::Timeout=120 update
            apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends \
                docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        elif command -v yum >/dev/null 2>&1; then
            yum install -y curl ca-certificates
            curl -fsSL https://get.docker.com | sh
        else
            echo '[ERROR] 不支持的包管理器，请手动安装 Docker CE。' >&2
            exit 1
        fi
    fi

    if [[ ! -f /etc/docker/daemon.json ]]; then
        mkdir -p /etc/docker
        cat > /etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
JSON
        systemctl restart docker 2>/dev/null || true
    fi

    systemctl enable --now docker
    echo "[INFO] 节点 $hostname Docker 环境已就绪 ($(docker --version))。"
}

cmd_deploy_mssql() {
    local setup_file=${1:?setup env file required}
    local hostname=${2:?hostname required}
    local docker_image=${3:?docker image required}
    local container_name=${4:?container name required}
    local compose_dir=${5:?compose dir required}
    local swarm_network=${6:?swarm network required}
    local data_dir=${7:?data_dir required}
    local log_dir=${8:?log_dir required}
    local secrets_dir=${9:?secrets_dir required}
    local certs_dir=${10:?certs_dir required}
    local mssql_conf_file=${11:?mssql_conf_file required}
    local backup_dir=${12:?backup_dir required}
    local dump_dir=${13:?dump_dir required}
    local errorlog_file=${14:?errorlog_file required}
    local data_mount=${15:?data_mount required}
    local backup_mount=${16:?backup_mount required}
    local log_mount=${17:?log_mount required}
    local extra_log_mount=${18:?extra_log_mount required}
    local sql_port=${19:-1433}
    local hadr_port=${20:-5022}
    local sql_memory_limit_mb=${21:-0}
    local mssql_uid=${22:-10001}
    local mssql_gid=${23:-0}
    local docker_tz=${24:-Asia/Shanghai}
    local extra_hosts_csv=${25:-}

    SETUP_FILE_TO_CLEAN=$setup_file
    [[ -r "$setup_file" ]] || { echo '[ERROR] 临时许可配置不可读。' >&2; exit 1; }
    source "$setup_file"

    if [[ -d "$errorlog_file" ]]; then
        echo "[WARN] 检测到 $errorlog_file 被误创建为目录，正在自动清理..." >&2
        rm -rf -- "$errorlog_file"
    fi
    if [[ -d "$mssql_conf_file" ]]; then
        echo "[WARN] 检测到 $mssql_conf_file 被误创建为目录，正在自动清理..." >&2
        rm -rf -- "$mssql_conf_file"
    fi

    # 统一创建宿主机持久化目录并授权给容器内 mssql 用户 (10001:0)
    install -d -o "$mssql_uid" -g "$mssql_gid" -m 0750 \
        "$data_dir" "$log_dir" "$secrets_dir" "$certs_dir" \
        "$backup_dir" "$dump_dir" \
        "$(dirname -- "$mssql_conf_file")" "$(dirname -- "$errorlog_file")"

    local d curr
    for d in "$data_dir" "$log_dir" "$secrets_dir" "$certs_dir" "$backup_dir" "$dump_dir" "$(dirname -- "$errorlog_file")"; do
        curr=$d
        while [[ -n "$curr" && "$curr" != '/' ]]; do
            chmod a+rx "$curr" 2>/dev/null || true
            curr=$(dirname -- "$curr")
        done
    done

    for d in "$data_mount" "$log_mount" "$backup_mount"; do
        if [[ -d "$d" ]]; then
            chown "${mssql_uid}:${mssql_gid}" "$d"
            chmod 0755 "$d"
        fi
    done
    if [[ -d "$extra_log_mount" ]]; then
        chown -R "${mssql_uid}:${mssql_gid}" "$extra_log_mount"
        chmod 0755 "$extra_log_mount"
    fi
    chown -R "${mssql_uid}:${mssql_gid}" \
        "$data_dir" "$log_dir" "$secrets_dir" "$certs_dir" "$backup_dir" "$dump_dir"

    # 生成 mssql.conf 并单独挂载进 /var/opt/mssql/mssql.conf
    cat > "$mssql_conf_file" <<CONF
[filelocation]
defaultdatadir = ${data_dir}
defaultlogdir = ${log_dir}
defaultbackupdir = ${backup_dir}
defaultdumpdir = ${dump_dir}
errorlogfile = ${errorlog_file}

[hadr]
hadrenabled = 1

[sqlagent]
enabled = true
CONF
    if ((10#$sql_memory_limit_mb > 0)); then
        printf '\n[memory]\nmemorylimitmb = %s\n' "$sql_memory_limit_mb" >> "$mssql_conf_file"
    fi
    chown "${mssql_uid}:${mssql_gid}" "$mssql_conf_file"
    chmod 0640 "$mssql_conf_file"

    mkdir -p -m 0750 "$compose_dir"

    local extra_hosts_yaml='' item
    IFS=',' read -r -a host_items <<< "$extra_hosts_csv"
    for item in "${host_items[@]}"; do
        [[ -n "$item" ]] && extra_hosts_yaml+="      - \"${item}\""$'\n'
    done

    local extra_log_vol=''
    if [[ -d "$extra_log_mount" ]]; then
        extra_log_vol="      - ${extra_log_mount}:${extra_log_mount}"$'\n'
    fi

    # 精准映射 /var/opt/mssql 下的 data/log/secrets/certs/mssql.conf 到宿主机 /data/mssql/*
    cat > "$compose_dir/docker-compose.yml" <<YAML
services:
  mssql:
    image: ${docker_image}
    container_name: ${container_name}
    hostname: ${hostname}
    restart: always
    environment:
      ACCEPT_EULA: "Y"
      MSSQL_PID: "\${MSSQL_PID:-Enterprise}"
      SA_PASSWORD: "\${MSSQL_SA_PASSWORD:-}"
      MSSQL_SA_PASSWORD: "\${MSSQL_SA_PASSWORD:-}"
      MSSQL_ENABLE_HADR: "1"
      MSSQL_AGENT_ENABLED: "true"
      TZ: "${docker_tz}"
    ports:
      - "${sql_port}:1433"
      - "${hadr_port}:5022"
    extra_hosts:
${extra_hosts_yaml}    volumes:
      - ${data_dir}:/var/opt/mssql/data
      - ${log_dir}:/var/opt/mssql/log
      - ${secrets_dir}:/var/opt/mssql/secrets
      - ${certs_dir}:/var/opt/mssql/certs
      - ${mssql_conf_file}:/var/opt/mssql/mssql.conf
      - ${data_mount}:${data_mount}
      - ${backup_mount}:${backup_mount}
${extra_log_vol}    networks:
      - ${swarm_network}

networks:
  ${swarm_network}:
    external: true
YAML
    chmod 0640 "$compose_dir/docker-compose.yml"

    echo "[INFO] 节点 $hostname 正在拉取镜像并启动容器 $container_name ..."
    cd "$compose_dir"
    if docker compose version >/dev/null 2>&1; then
        ACCEPT_EULA=Y MSSQL_PID="$MSSQL_PID" MSSQL_SA_PASSWORD="$MSSQL_SA_PASSWORD" \
            docker compose up -d --force-recreate
    elif command -v docker-compose >/dev/null 2>&1; then
        ACCEPT_EULA=Y MSSQL_PID="$MSSQL_PID" MSSQL_SA_PASSWORD="$MSSQL_SA_PASSWORD" \
            docker-compose up -d --force-recreate
    else
        echo '[ERROR] 未找到 docker compose 或 docker-compose 命令。' >&2
        exit 1
    fi

    unset MSSQL_SA_PASSWORD MSSQL_PID

    local elapsed=0 ready=0
    while ((elapsed < 60)); do
        if [[ "$(docker inspect -f '{{.State.Running}}' "$container_name" 2>/dev/null || echo false)" != 'true' ]]; then
            echo '[ERROR] SQL Server 容器已异常退出，日志如下：' >&2
            docker logs --tail 50 "$container_name" >&2 || true
            exit 1
        fi
        if docker logs "$container_name" 2>&1 | grep -q 'SQL Server is now ready for client connections'; then
            ready=1
            break
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done

    if ((ready == 0)); then
        echo '[WARN] 60 秒内未在日志中捕获到就绪关键字，但容器仍在运行，输出最近 30 行日志供核查：' >&2
        docker logs --tail 30 "$container_name" >&2 || true
    fi

    echo "[INFO] 节点 $hostname SQL Server 2019 容器部署完成，1433/5022 端口已映射。"
}

case "$action" in
    install_docker) cmd_install_docker "$@" ;;
    deploy_mssql)   cmd_deploy_mssql "$@" ;;
    *) echo "[ERROR] 未知子命令：$action" >&2; exit 1 ;;
esac