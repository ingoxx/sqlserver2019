#!/bin/bash
# desc：初始化脚本（主从部署前置配置）
# ------------- 部署目录默认在 /root 下 ------------

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR" || exit 1

# 格式化日志输出函数
log_info() { echo -e "\033[32m[INFO] $1\033[0m"; }
log_warn() { echo -e "\033[33m[WARN] $1\033[0m"; }
log_err() { echo -e "\033[31m[ERROR] $1\033[0m"; }

# 引入外部全局变量配置文件 val.sh
if [ ! -f "./val.sh" ]; then
    log_err "未找到配置文件 ./val.sh，请确认文件是否存在！"
    exit 1
fi
source ./val.sh

# --- 基础配置变量 ---
# NIC="ens5"                 # 默认网卡名称，可根据实际环境修改
PEM_FILE="${PEM:-./pem/mssql.pem}"  # 优先使用 val.sh 中的 PEM 变量，若无则使用默认路径
INIT_TXT_FILE="./servers/init.txt"
SERVERS1_TXT="./servers/servers1.txt"
SERVERS2_TXT="./servers/servers2.txt"
HOSTS_TXT="./servers/hosts.txt"

is_valid_ipv4() {
    local address=$1
    local octet
    local octets=()

    [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || return 1
    done
}

require_setup_prerequisites() {
    local answer

    read -p "是否已配置 SSH 免密登录并测试通过 (y/n): " answer
    if [[ "${answer,,}" != "y" ]]; then
        log_err "未配置免密登录，无法继续。"
        return 1
    fi

    if [ ! -f "$PEM_FILE" ]; then
        log_err "未找到 SSH 密钥文件：$PEM_FILE"
        return 1
    fi
    chmod 600 "$PEM_FILE"
    log_info "已确保密钥文件 ${PEM_FILE} 权限为 600"

    read -p "相关节点是否已挂载 /data、/nas（需要日志盘的节点也已挂载 /log）(y/n): " answer
    if [[ "${answer,,}" != "y" ]]; then
        log_err "请先完成磁盘挂载，再运行初始化流程。"
        return 1
    fi
}

collect_initial_ips() {
    local raw item
    local entered_ips=()

    while true; do
        read -r -p "请输入节点内网 IP（主节点在前，使用空格或逗号分隔）: " raw
        IFS=', ' read -r -a entered_ips <<< "$raw"
        servers=()
        local invalid=0

        for item in "${entered_ips[@]}"; do
            [ -z "$item" ] && continue
            if ! is_valid_ipv4 "$item"; then
                log_err "无效的 IPv4 地址：$item"
                invalid=1
                break
            fi
            if [[ " ${servers[*]} " == *" $item "* ]]; then
                log_err "IP 地址重复：$item"
                invalid=1
                break
            fi
            servers+=("$item")
        done

        if [ "$invalid" -eq 0 ] && [ "${#servers[@]}" -gt 0 ]; then
            return 0
        fi
        log_warn "请重新输入至少一个有效且不重复的节点 IP。"
    done
}

register_expansion_node() {
    local new_ip new_node max_id=0 node_ip node_name answer registered_node=""
    local -a existing_ips=() all_ips=()

    if [ ! -s "$SERVERS1_TXT" ] || [ ! -s "$HOSTS_TXT" ]; then
        log_err "节点清单不完整，无法登记扩容节点。"
        return 1
    fi

    while read -r node_ip node_name _; do
        [[ -z "$node_ip" || -z "$node_name" ]] && continue
        existing_ips+=("$node_ip")
        if [[ "$node_name" =~ ^mssql-([0-9]+)$ ]] && ((BASH_REMATCH[1] > max_id)); then
            max_id=${BASH_REMATCH[1]}
        fi
    done < "$HOSTS_TXT"

    read -r -p "请输入新副本的内网 IP: " new_ip
    if ! is_valid_ipv4 "$new_ip"; then
        log_err "无效的 IPv4 地址：$new_ip"
        return 1
    fi

    for node_ip in "${existing_ips[@]}"; do
        if [ "$node_ip" = "$new_ip" ]; then
            while read -r node_ip node_name _; do
                if [ "$node_ip" = "$new_ip" ]; then
                    registered_node=$node_name
                    break
                fi
            done < "$HOSTS_TXT"
            break
        fi
    done

    if [ -n "$registered_node" ]; then
        if ! grep -Fxq "$registered_node" "$SERVERS2_TXT" 2>/dev/null; then
            log_err "$new_ip 已登记为 $registered_node，且不在待添加副本列表中；不会重复登记。"
            return 1
        fi
        new_node=$registered_node
        log_warn "$new_ip ($new_node) 已在待添加列表中，将重试同步节点清单。"
    else
        if ((max_id >= 4)); then
            log_err "当前部署脚本仅支持 mssql-1 至 mssql-4，不能继续自动编号。"
            return 1
        fi
        new_node="mssql-$((max_id + 1))"
    fi

    echo "将登记新节点：$new_ip -> $new_node"
    read -r -p "确认继续？(y/n): " answer
    if [[ "${answer,,}" != "y" ]]; then
        log_warn "已取消扩容登记。"
        return 0
    fi

    require_setup_prerequisites || return 1

    if [ -z "$registered_node" ]; then
        log_info "正在为 $new_ip 设置主机名 $new_node..."
        if ! /bin/bash ./ssh.sh "$new_ip" "hostnamectl set-hostname $new_node"; then
            log_err "无法连接新节点或设置 hostname 失败；本地清单尚未更新。"
            return 1
        fi
    fi

    mkdir -p ./servers
    grep -Fxq "$new_node" "$SERVERS1_TXT" 2>/dev/null || printf '%s\n' "$new_node" >> "$SERVERS1_TXT"
    grep -Fq "$new_ip $new_node" "$HOSTS_TXT" 2>/dev/null || printf '%s %s\n' "$new_ip" "$new_node" >> "$HOSTS_TXT"
    grep -Fxq "$new_ip" "$INIT_TXT_FILE" 2>/dev/null || printf '%s\n' "$new_ip" >> "$INIT_TXT_FILE"
    grep -Fxq "$new_node" "$SERVERS2_TXT" 2>/dev/null || printf '%s\n' "$new_node" >> "$SERVERS2_TXT"

    mapfile -t all_ips < <(awk '{print $1}' "$HOSTS_TXT" | awk '!seen[$0]++')
    for node_ip in "${all_ips[@]}"; do
        log_info "正在向 $node_ip 同步节点清单并更新 /etc/hosts..."
        if ! /bin/bash ./ssh.sh "$node_ip" "mkdir -p /root/db/docker/servers"; then
            log_err "无法在 $node_ip 创建部署清单目录；可重新运行扩容登记以重试。"
            return 1
        fi
        if ! /bin/bash ./scp.sh "$node_ip" "$SCRIPT_DIR/servers" /root/db/docker/; then
            log_err "部署目录同步到 $node_ip 失败；可重新运行扩容登记以重试同步。"
            return 1
        fi
        if ! /bin/bash ./ssh.sh "$node_ip" "sed -i '/mssql-/d' /etc/hosts && cat /root/db/docker/servers/hosts.txt >> /etc/hosts"; then
            log_err "$node_ip 的 /etc/hosts 更新失败；可重新运行扩容登记以重试同步。"
            return 1
        fi
    done

    log_info "扩容节点 $new_node 已登记。接下来仍需按部署流程准备 Docker/Swarm，并部署 MSSQL 容器后再加入 AG。"
}

# 已完成初始化的集群只允许走扩容登记，避免误重跑全量初始化。
if [ -f "./init.log" ]; then
    echo "检测到当前集群已完成初始化。"
    echo "  [1] 登记一个新的副本节点"
    echo "  [0] 退出"
    read -r -p "请选择操作: " INIT_ACTION
    case "$INIT_ACTION" in
        1) register_expansion_node; exit $? ;;
        0) exit 0 ;;
        *) log_err "无效选项。"; exit 1 ;;
    esac
fi

if [ -s "$SERVERS1_TXT" ] || [ -s "$HOSTS_TXT" ]; then
    log_warn "检测到已有节点清单；首次初始化将根据本次输入重建清单。"
    read -r -p "确认继续首次初始化？(y/n): " answer
    if [[ "${answer,,}" != "y" ]]; then
        log_warn "已取消。"
        exit 0
    fi
fi

collect_initial_ips

# 1. 创建 SSH Key 阶段
#if [ ! -f "./key-init.log" ]; then
#    log_info "未检测到初始化日志，正在运行创建 SSH Key 脚本..."
#    if bash ./create_ssh_key.sh; then
#        echo "1" > ./key-init.log
#        log_info "SSH Key 脚本运行完成。"
#        log_warn "请先手动配置好所有节点的免密登录，测试通过后再重新运行此脚本。"
#        exit 0
#    else
#        log_err "执行 ./create_ssh_key.sh 失败。"
#        exit 1
#    fi
#fi

# 2. 检查 SSH、密钥与磁盘挂载前置条件
require_setup_prerequisites || exit 1

# 5. 获取本机内网 IP
# 优先使用现代 ip 命令，若不存在则回退至 ifconfig
if command -v ip >/dev/null 2>&1; then
    ip=$(ip -4 addr show dev "$NIC" 2>/dev/null | grep -oP '(?<=inet )\d+(\.\d+){3}' | head -n 1)
else
    ip=$(ifconfig "$NIC" 2>/dev/null | grep -oP "(?<=inet )\d+(\.\d+){3}" | head -n 1)
fi

if [ -z "$ip" ]; then
    log_err "获取网卡 ${NIC} 的 IP 失败，请确认网卡名称是否正确。"
    exit 1
fi
log_info "当前节点内网 IP 为: $ip"

# 6. 保存本次交互录入的节点 IP
# 7. 重新生成主机名映射文件（防止重复运行脚本时累加数据或逻辑发生混乱）
log_info "正在生成节点映射配置..."
mkdir -p "$(dirname "$SERVERS1_TXT")"
> "$SERVERS1_TXT"
> "$HOSTS_TXT"
printf '%s\n' "${servers[@]}" > "$INIT_TXT_FILE"
: > "$SERVERS2_TXT"

for idx in "${!servers[@]}"; do
    server_id=$((idx + 1))
    node_ip="${servers[$idx]}"
    node_name="mssql-$server_id"
    
    echo "$node_name" >> "$SERVERS1_TXT"
    echo "$node_ip $node_name" >> "$HOSTS_TXT"
done

# 8. 修改远程节点 Hostname
log_info "正在远程设置各节点 hostname..."
for idx in "${!servers[@]}"; do
    server_id=$((idx + 1))
    node_ip="${servers[$idx]}"
    node_name="mssql-$server_id"
    
    log_info "修改 $node_ip 节点的 hostname 为 $node_name..."
    if ! /bin/bash ./ssh.sh "$node_ip" "hostnamectl set-hostname $node_name"; then
        log_err "远程连接 $node_ip 并设置 hostname 失败。"
        exit 1
    fi
done

# 9. 分发部署配置并更新 /etc/hosts
log_info "正在分发部署配置并配置 hosts..."
for node_ip in "${servers[@]}"; do
    log_info "分发配置至 $node_ip..."
    if ! /bin/bash ./ssh.sh "$node_ip" "mkdir -p /root/db"; then
        log_err "无法在 $node_ip 创建部署目录。"
        exit 1
    fi
    if ! /bin/bash ./scp.sh "$node_ip" "$SCRIPT_DIR" /root/db/; then
        log_err "分发配置到 $node_ip 失败。"
        exit 1
    fi
    
    log_info "更新 $node_ip 节点的 /etc/hosts..."
    # 幂等处理：先清除可能存在的旧 mssql 节点配置，再追加写入最新配置
    /bin/bash ./ssh.sh "$node_ip" "sed -i '/mssql-/d' /etc/hosts && cat /root/db/docker/servers/hosts.txt >> /etc/hosts"
done

# 10. 各节点安装 Docker
log_info "正在各节点安装 Docker..."
for node_ip in "${servers[@]}"; do
    log_info "在 $node_ip 节点执行 Docker 安装脚本..."
    if ! /bin/bash ./ssh.sh "$node_ip" "/bin/bash /root/db/docker/install_docker.sh"; then
        log_err "$node_ip 安装 Docker 失败！"
        exit 1
    fi
done

# 11. 配置 Docker 集群
# 规避 hostname 命令在当前运行 Shell 未重新登录时可能无法即时生效的问题。
# 直接比对当前 IP 是否为服务器列表的第一个 IP（主节点 IP）。
primary_ip="${servers[0]}"
if [ "$ip" = "$primary_ip" ]; then
    log_info "当前节点为主节点 ($primary_ip)，准备配置 Docker Swarm 集群..."
    
    # 避免在 Swarm 已经激活的状态下重复执行初始化报错
    if ! docker info 2>/dev/null | grep -q "Swarm: active"; then
        # 继承您的修改：将 Swarm 初始化输出记录到 swarm-token.log，确保能截获加入 Token
        docker swarm init --advertise-addr "$ip" 2>&1 | tee /root/db/docker/docker-swarm-token.log
        docker network create --driver=overlay --attachable mnt --subnet=172.100.100.0/24
        log_info "Docker Swarm 初始化完成，Token 已记录至 /root/db/docker/docker-swarm-token.log"
    else
        log_warn "Docker Swarm 已经处于激活状态，跳过初始化步骤。"
    fi
else
    log_info "当前节点 ($ip) 不是主节点 ($primary_ip)，无需初始化 Swarm。请后续根据 Token 将此节点加入主节点集群。"
fi

# 12. 标记 init 完成
echo "1" > ./init.log
log_info "初始化脚本执行完毕！"