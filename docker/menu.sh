#!/bin/bash
# desc：部署菜单
# ---------------------------------------------------------

# 前置检查
if [ ! -f "init.log" ]; then
    echo -e "\033[31m[错误] 请先执行初始化脚本: ./init.sh\033[0m"
    exit 1
fi

# --- 全局工具函数 ---

# 1. 延时加载动画
loading() {
    local seconds=${1:-3}
    for ((i=0; i<seconds; i++)); do
        echo -n "."
        sleep 1
    done
    echo ""
}

# 2. 交互暂停并返回主菜单提示
pause_and_return() {
    echo -e "\033[33m$1\033[0m"
    loading 3
}

# 3. Y/N 确认交互
confirm() {
    local prompt="$1"
    read -p "${prompt} (y/n): " ans
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

# 4. 获取并在屏幕输出已存在的 AG 列表
show_ag_list() {
    echo -e "\t-------- 已存在的 AG 组 --------"
    if [ -s "./ag/ag.log" ]; then
        cat ./ag/ag.log | while read -r line; do echo -e "\t$line"; done
        return 0
    else
        echo -e "\t暂无 AG，请先创建 AG。"
        return 1
    fi
}

# --- 核心业务功能函数 ---

# 0. 部署 MSSQL
deploy_mssql() {
    while true; do
        clear
        echo -e "------------------ 服务器列表 ------------------------\n"
        local in_log="./install/in.log"
        [[ ! -f "$in_log" ]] && touch "$in_log"
        
        # 读取服务器列表并展示
        mapfile -t servers < ./servers/servers1.txt
        for i in "${!servers[@]}"; do
            # 精准匹配节点名称
            if grep -q -w "${servers[$i]}" "$in_log"; then
                echo -e "\t$i ${servers[$i]} \033[32m(已安装mssql)\033[0m"
            else
                echo -e "\t$i ${servers[$i]}"
            fi
        done
        echo ""

        read -p "请选择编号 (0-$((${#servers[@]}-1)), 多个用逗号隔开, 输入 exit 返回): " inputs
        [[ "$inputs" == "exit" ]] && return

        # Bash 原生解析逗号分隔符
        IFS=',' read -ra sel_idx <<< "$inputs"
        local selected_nodes=()
        local invalid=0

        for idx in "${sel_idx[@]}"; do
            idx="${idx// /}" # 去除输入中可能的空格
            # 校验是否为合法数字及越界检查
            if [[ "$idx" =~ ^[0-9]+$ ]] && [[ "$idx" -ge 0 && "$idx" -lt "${#servers[@]}" ]]; then
                selected_nodes+=("${servers[$idx]}")
            else
                invalid=1; break
            fi
        done

        if [[ $invalid -eq 1 || ${#selected_nodes[@]} -eq 0 ]]; then
            pause_and_return "无效选择或输入格式错误!"
            continue
        fi

        # 格式化展示所选节点名
        local data="${selected_nodes[*]}"
        
        if confirm "所选节点 [ $data ], 确定安装 MSSQL 吗?"; then
            echo -e "\033[32m----------------- 3秒后开始依次部署 MSSQL -----------------\033[0m"
            loading 3
            
            for node in "${selected_nodes[@]}"; do
                echo -e "\033[36m\n>>> 开始部署节点: $node <<<\033[0m"
                /bin/bash ./install_mssql.sh "$node"
                
                # 部署成功一个，即刻写入记录一次
                if ! grep -q -w "$node" "$in_log"; then
                    echo "$node" >> "$in_log"
                fi
            done
            
            echo -e "\n\033[32m所选节点 MSSQL 安装流程结束。\n*注意: 必须要主从副本的 1433 端口互通才能开始后续操作。\033[0m\n"
            loading 10
            return
        else
            pause_and_return "已取消操作。"
        fi
    done
}

# 1. 创建 AG 组
create_ag() {
    while true; do
        clear
        show_ag_list
        echo -e "\n------------------ 服务器列表 ------------------------"
        mapfile -t servers < ./servers/servers1.txt
        for i in "${!servers[@]}"; do echo -e "\t$i ${servers[$i]}"; done
        echo ""

        read -p "请输入要创建的 AG 名 (输入 exit 返回): " ag_name
        [[ "$ag_name" == "exit" ]] && return
        
        # 检查 AG 是否已存在
        if grep -q "$ag_name|" ./ag/ag.log 2>/dev/null; then
            pause_and_return "AG [$ag_name] 已存在，请更换名称。"
            continue
        fi

        read -p "请选择 主副本 编号 (0-$((${#servers[@]}-1))): " m_idx
        read -p "请选择 从副本 编号 (0-$((${#servers[@]}-1))): " s_idx
        read -p "请选择同步模式 (1: SYNCHRONOUS_COMMIT / 2: ASYNCHRONOUS_COMMIT): " sync_mode_input

        # 校验输入
        if [[ -z "${servers[$m_idx]}" || -z "${servers[$s_idx]}" ]]; then
            pause_and_return "节点选择无效！"
            continue
        fi
        if [[ "$m_idx" == "$s_idx" ]]; then
            pause_and_return "主从副本不能是同一台机器！"
            continue
        fi

        local sync_mode="SYNCHRONOUS_COMMIT"
        [[ "$sync_mode_input" == "2" ]] && sync_mode="ASYNCHRONOUS_COMMIT"

        local master="${servers[$m_idx]}"
        local slave="${servers[$s_idx]}"

        if confirm "确定让 $master(主) 和 $slave(从) 创建 AG [$ag_name]，模式: $sync_mode 吗?"; then
            echo -e "\033[32m----------------- 3秒后开始创建 AG -----------------\033[0m"
            loading 3

            local rid=$RANDOM
            local create_ag_sql="./sql/log/create_ag_${rid}.sql"
            local replca_add_sql="./sql/log/replca_add_${rid}.sql"
            cp ./sql/create_ag_demo.sql "$create_ag_sql"
            cp ./sql/replica_add_ag_demo.sql "$replca_add_sql"

            local check_ag=$(($(wc -l < ./ag/ag.log 2>/dev/null || echo 0) + 1))

            # 主副本 SQL 替换
            sed -i "s/mssql-111/$master/g; s/mssql-222/$slave/g; s/SYNCHRONOUS_COMMIT_222/$sync_mode/g; s/\<ClusterAG\>/$ag_name/g; s/\<ClusterAG2\>/$ag_name/g; s/ag_certificate/ag_certificate_$check_ag/g; s/ag_login/ag_login_$check_ag/g; s/ag_user/ag_user_$check_ag/g" "$create_ag_sql"
            /bin/bash ./run_sql.sh "$master" "$create_ag_sql"

            # 从副本 SQL 替换
            sed -i "s/\<ClusterAG\>/$ag_name/g; s/\<ClusterAG2\>/$ag_name/g; s/ag_certificate/ag_certificate_$check_ag/g; s/ag_login/ag_login_$check_ag/g; s/ag_user/ag_user_$check_ag/g" "$replca_add_sql"
            
            # 证书拷贝逻辑
            /bin/bash ./ssh.sh "$master" "docker cp $master:/var/opt/mssql/ag_certificate_$check_ag.cert /opt/ && docker cp $master:/var/opt/mssql/ag_certificate_$check_ag.key /opt/"
            /bin/bash ./ssh.sh "$master" "cd /root/db/docker; bash ./scp.sh $slave /opt/ag_certificate_$check_ag.cert /opt/; bash ./scp.sh $slave /opt/ag_certificate_$check_ag.key /opt/"
            /bin/bash ./ssh.sh "$slave" "docker cp /opt/ag_certificate_$check_ag.cert $slave:/var/opt/mssql/ && docker cp /opt/ag_certificate_$check_ag.key $slave:/var/opt/mssql/ && docker exec -uroot $slave chown mssql.mssql /var/opt/mssql/ag_certificate_$check_ag.cert /var/opt/mssql/ag_certificate_$check_ag.key"

            # 执行从节点加入及验证
            /bin/bash ./run_sql.sh "$slave" "$replca_add_sql"
            /bin/bash ./run_sql.sh "$master" "./sql/verify.sql"

            echo -e "\n\033[32m$ag_name 创建完成。\033[0m"
            echo "$master:$slave:$ag_name|$check_ag" >> ./ag/ag.log
            pause_and_return "操作结束，返回主菜单..."
            return
        else
            pause_and_return "已取消。"
        fi
    done
}

# 2. 添加新副本
add_replica() {
    while true; do
        clear
        show_ag_list || { pause_and_return ""; return; }
        
        echo -e "\n------------------ 新副本备选列表 ------------------------"
        if [ ! -s "./servers/servers2.txt" ]; then
            pause_and_return "没有可用的新副本节点 (servers2.txt 为空)。"
            return
        fi
        mapfile -t new_servers < ./servers/servers2.txt
        for i in "${!new_servers[@]}"; do echo -e "\t$i ${new_servers[$i]}"; done
        echo ""

        read -p "请输入要添加到的 AG 组名 (输入 exit 返回): " ag_name
        [[ "$ag_name" == "exit" ]] && return

        if ! grep -q "$ag_name|" ./ag/ag.log; then
            pause_and_return "AG [$ag_name] 不存在!"
            continue
        fi

        read -p "请选择新副本节点编号 (0-$((${#new_servers[@]}-1))): " s_idx
        read -p "请选择同步模式 (1: SYNCHRONOUS_COMMIT / 2: ASYNCHRONOUS_COMMIT): " sync_mode_input

        if [[ -z "${new_servers[$s_idx]}" ]]; then
            pause_and_return "无效的节点选择!"
            continue
        fi

        local sync_mode="SYNCHRONOUS_COMMIT"
        [[ "$sync_mode_input" == "2" ]] && sync_mode="ASYNCHRONOUS_COMMIT"
        local new_node="${new_servers[$s_idx]}"

        if confirm "确定将 $new_node 加入到 $ag_name, 模式: $sync_mode 吗?"; then
            echo -e "\033[32m----------------- 3秒后开始添加副本 -----------------\033[0m"
            loading 3

            local master=$(grep "$ag_name|" ./ag/ag.log | cut -d':' -f1)
            local check_ag=$(grep "$ag_name|" ./ag/ag.log | cut -d'|' -f2)
            local rid=$RANDOM
            local add_replca_sql="./sql/log/add_replca_${rid}.sql"
            local replca_add_sql="./sql/log/replca_add_${rid}.sql"

            if ! cp ./sql/add_new_replica_demo.sql "$add_replca_sql" || ! cp ./sql/replica_add_ag_demo.sql "$replca_add_sql"; then
                pause_and_return "复制 SQL 模板失败，$new_node 仍保留在 servers2.txt 中。"
                return
            fi

            # 替换 SQL
            sed -i "s/mssql-111/$new_node/g; s/ASYNCHRONOUS_COMMIT_111/$sync_mode/g; s/\<ClusterAG\>/$ag_name/g; s/\<ClusterAG2\>/$ag_name/g" "$add_replca_sql"
            if ! /bin/bash ./run_sql.sh "$master" "$add_replca_sql"; then
                pause_and_return "主节点注册新副本失败，$new_node 仍保留在 servers2.txt 中。"
                return
            fi

            sed -i "s/\<ClusterAG\>/$ag_name/g; s/\<ClusterAG2\>/$ag_name/g; s/ag_certificate/ag_certificate_$check_ag/g; s/ag_login/ag_login_$check_ag/g; s/ag_user/ag_user_$check_ag/g" "$replca_add_sql"

            # 证书拷贝
            if ! /bin/bash ./ssh.sh "$master" "docker cp $master:/var/opt/mssql/ag_certificate_$check_ag.cert /opt/ && docker cp $master:/var/opt/mssql/ag_certificate_$check_ag.key /opt/"; then
                pause_and_return "从主节点导出 AG 证书失败，$new_node 仍保留在 servers2.txt 中。"
                return
            fi
            if ! /bin/bash ./ssh.sh "$master" "cd /root/db/docker; bash ./scp.sh $new_node /opt/ag_certificate_$check_ag.cert /opt/; bash ./scp.sh $new_node /opt/ag_certificate_$check_ag.key /opt/"; then
                pause_and_return "向 $new_node 分发 AG 证书失败，候选节点仍保留。"
                return
            fi
            if ! /bin/bash ./ssh.sh "$new_node" "docker cp /opt/ag_certificate_$check_ag.cert $new_node:/var/opt/mssql/ && docker cp /opt/ag_certificate_$check_ag.key $new_node:/var/opt/mssql/ && docker exec -uroot $new_node chown mssql.mssql /var/opt/mssql/ag_certificate_$check_ag.cert /var/opt/mssql/ag_certificate_$check_ag.key"; then
                pause_and_return "在 $new_node 容器中安装 AG 证书失败，候选节点仍保留。"
                return
            fi

            # 执行 SQL 并更新记录
            if ! /bin/bash ./run_sql.sh "$new_node" "$replca_add_sql"; then
                pause_and_return "副本加入 SQL 执行失败，$new_node 仍保留在 servers2.txt 中。"
                return
            fi
            # sed -i "s/$ag_name/$new_node:&/g" ./ag/ag.log
            sed -i "s/${ag_name}|/${new_node}:&/g" ./ag/ag.log
            sed -i "/^${new_node}$/d" ./servers/servers2.txt
            echo -e "\n\033[32m$new_node 添加完成。\033[0m"
            if ! /bin/bash ./run_sql.sh "$master" "./sql/verify.sql"; then
                pause_and_return "副本加入命令已成功，但 AG 验证失败；节点记录已更新，请检查 AG 状态。"
                return
            fi
            pause_and_return "操作结束，返回主菜单..."
            return
        else
            pause_and_return "已取消。"
        fi
    done
}

# 3. 将 Database 加入 / 退出 AG
manage_db_in_ag() {
    local action=$1 # 接收参数：add 或 remove
    while true; do
        clear
        show_ag_list || { pause_and_return ""; return; }
        echo ""

        local action_zh="加入"
        local sql_keyword="ADD"
        local demo_file="./sql/add_db_to_ag_demo.sql"
        if [[ "$action" == "remove" ]]; then
            action_zh="退出"
            sql_keyword="REMOVE"
            demo_file="./sql/remove_db_to_ag_demo.sql"
        fi

        read -p "请输入要操作的 AG 组名 (输入 exit 返回): " ag_name
        [[ "$ag_name" == "exit" ]] && return

        if ! grep -q "$ag_name|" ./ag/ag.log; then
            pause_and_return "AG [$ag_name] 不存在!"
            continue
        fi

        # -------------- 改进部分：预设数据库列表映射 ----------------
        local available_dbs=("MGCenter" "MGGame" "MGMatch" "MGStock" "MGUsers" "MGActivity" "MGLog")
        
        echo -e "\n##### 可选的db #####"
        for i in "${!available_dbs[@]}"; do
            echo "$((i+1)). ${available_dbs[$i]}"
        done
        
        read -p "请输入对应的db编号 (多个请用逗号隔开): " db_indices
        [[ -z "$db_indices" || "$db_indices" == "exit" ]] && return

        # 解析用户输入的编号并映射
        IFS=',' read -ra idx_arr <<< "$db_indices"
        local selected_dbs=()
        local invalid_db=0

        for idx in "${idx_arr[@]}"; do
            idx="${idx// /}" # 去除多余空格
            # 用户看到的是 1-7，对应数组的 0-6，所以要判断输入的是有效数字
            if [[ "$idx" =~ ^[0-9]+$ ]] && [[ "$idx" -ge 1 && "$idx" -le "${#available_dbs[@]}" ]]; then
                selected_dbs+=("${available_dbs[$((idx-1))]}")
            else
                invalid_db=1; break
            fi
        done

        if [[ $invalid_db -eq 1 || ${#selected_dbs[@]} -eq 0 ]]; then
            pause_and_return "输入的编号无效或格式不正确!"
            continue
        fi

        # 拼接选中的 DB 名称，以逗号相连
        local db_names_joined
        db_names_joined=$(IFS=, ; echo "${selected_dbs[*]}")

        # 动态生成人性化的确认提示
        local confirm_msg=""
        if [[ "$action" == "add" ]]; then
            confirm_msg="确定将 ${db_names_joined} 加入到 ${ag_name} AG组吗"
        else
            confirm_msg="确定将 ${db_names_joined} 从 ${ag_name} AG组中退出吗"
        fi

        if confirm "$confirm_msg"; then
            echo -e "\033[32m----------------- 3秒后执行 $action_zh -----------------\033[0m"
            loading 3

            local temp_sql="./sql/log/${action}_db_to_ag_$RANDOM.sql"
            cp "$demo_file" "$temp_sql"
            local master=$(grep "$ag_name|" ./ag/ag.log | cut -d':' -f1)

            # 遍历选定的实际库名进行组装 SQL
            for db in "${selected_dbs[@]}"; do
                echo "ALTER AVAILABILITY GROUP [$ag_name] $sql_keyword DATABASE [$db];" >> "$temp_sql"
            done

            /bin/bash ./run_sql.sh "$master" "$temp_sql"
            echo -e "\n\033[32mDB $action_zh 操作完成。\033[0m"
            pause_and_return "操作结束，返回主菜单..."
            return
        else
            pause_and_return "已取消。"
        fi
    done
}

# 5. 删除指定副本
remove_replica() {
    while true; do
        clear
        show_ag_list || { pause_and_return ""; return; }
        echo ""

        read -p "请输入要操作的 AG 组名 (输入 exit 返回): " ag_name
        [[ "$ag_name" == "exit" ]] && return

        if ! grep -q "$ag_name|" ./ag/ag.log; then
            pause_and_return "AG [$ag_name] 不存在!"
            continue
        fi

        local master=$(grep "$ag_name|" ./ag/ag.log | cut -d':' -f1)
        read -p "请输入要删除的副本名称(注意: 主副本 $master 无法删除, 多个用逗号隔开): " reps
        [[ -z "$reps" ]] && { pause_and_return "输入无效!"; continue; }

        if confirm "确定要从 $ag_name 里删除副本 [$reps] 吗?"; then
            echo -e "\033[32m----------------- 3秒后执行删除 -----------------\033[0m"
            loading 3

            local temp_sql="./sql/log/remove_ag_replica_$RANDOM.sql"
            cp ./sql/remove_ag_replica_demo.sql "$temp_sql"
            
            IFS=',' read -ra rep_arr <<< "$reps"
            local valid=1
            for rep in "${rep_arr[@]}"; do
                rep="${rep// /}"
                if [[ "$rep" == "$master" || ! $(grep "$ag_name|" ./ag/ag.log | grep "$rep") ]]; then
                    valid=0; break
                fi
                echo "ALTER AVAILABILITY GROUP [$ag_name] REMOVE REPLICA ON '$rep';" >> "$temp_sql"
            done

            if [[ $valid -eq 0 ]]; then
                pause_and_return "校验失败！包含主节点或节点不存在于该 AG 中。"
                continue
            fi

            if /bin/bash ./run_sql.sh "$master" "$temp_sql"; then
                for rep in "${rep_arr[@]}"; do
                    rep="${rep// /}"
                    sed -i "s/${rep}://g" ./ag/ag.log
                done
            fi

            echo -e "\n\033[32m副本删除完成。\033[0m"
            pause_and_return "操作结束，返回主菜单..."
            return
        else
            pause_and_return "已取消。"
        fi
    done
}

# 6. 删除可用性组
drop_ag() {
    while true; do
        clear
        show_ag_list || { pause_and_return ""; return; }
        echo ""

        read -p "请输入要删除的 AG 组名 (输入 exit 返回): " ag_name
        [[ "$ag_name" == "exit" ]] && return

        if ! grep -q "$ag_name|" ./ag/ag.log; then
            pause_and_return "AG [$ag_name] 不存在!"
            continue
        fi

        if confirm "\033[31m高危操作！确定要彻底删除可用性组 $ag_name 吗?\033[0m"; then
            echo -e "\033[31m----------------- 3秒后删除 AG: $ag_name -----------------\033[0m"
            loading 3

            local master=$(grep "$ag_name|" ./ag/ag.log | cut -d':' -f1)
            local temp_sql="./sql/log/remove_ag_$RANDOM.sql"
            cp ./sql/remove_ag_demo.sql "$temp_sql"
            echo "DROP AVAILABILITY GROUP [$ag_name];" >> "$temp_sql"

            if /bin/bash ./run_sql.sh "$master" "$temp_sql"; then
                sed -i "/$ag_name|/d" ./ag/ag.log
            fi

            echo -e "\n\033[32mAG [$ag_name] 删除完成。\033[0m"
            pause_and_return "操作结束，返回主菜单..."
            return
        else
            pause_and_return "已取消。"
        fi
    done
}

# 7. 删除 MSSQL (卸载并清理记录)
remove_mssql() {
    while true; do
        clear
        echo -e "------------------ 已安装 MSSQL 的服务器列表 ------------------------\n"
        local in_log="./install/in.log"
        if [[ ! -f "$in_log" ]] || [[ ! -s "$in_log" ]]; then
            pause_and_return "当前没有任何记录显示已安装 MSSQL 的节点。"
            return
        fi
        
        mapfile -t servers < ./servers/servers1.txt
        for i in "${!servers[@]}"; do
            if grep -q -w "${servers[$i]}" "$in_log"; then
                echo -e "\t$i ${servers[$i]} \033[32m(已安装)\033[0m"
            else
                echo -e "\t$i ${servers[$i]} \033[90m(未安装)\033[0m"
            fi
        done
        echo ""

        read -p "请选择要删除 MSSQL 的节点编号 (0-$((${#servers[@]}-1)), 多个用逗号隔开, 输入 exit 返回): " inputs
        [[ "$inputs" == "exit" ]] && return

        IFS=',' read -ra sel_idx <<< "$inputs"
        local selected_nodes=()
        local invalid=0

        for idx in "${sel_idx[@]}"; do
            idx="${idx// /}"
            if [[ "$idx" =~ ^[0-9]+$ ]] && [[ "$idx" -ge 0 && "$idx" -lt "${#servers[@]}" ]]; then
                # 精准匹配 (避免 mssql-1 误匹配到 mssql-10)
                if grep -q -w "${servers[$idx]}" "$in_log"; then
                    selected_nodes+=("${servers[$idx]}")
                else
                    echo -e "\033[33m[提示] 节点 ${servers[$idx]} 并没有安装 MSSQL，已跳过。\033[0m"
                    sleep 1
                fi
            else
                invalid=1; break
            fi
        done

        if [[ $invalid -eq 1 ]]; then
            pause_and_return "无效选择或输入格式错误!"
            continue
        fi
        if [[ ${#selected_nodes[@]} -eq 0 ]]; then
            pause_and_return "未选择任何有效且已安装 MSSQL 的节点。"
            continue
        fi

        local data="${selected_nodes[*]}"
        echo -e "\n\033[31m[高危警告] 您即将卸载以下节点的 MSSQL: [ $data ]\033[0m"
        echo -e "\033[31m此操作将彻底删除该节点的数据库、相关容器，并且会同时清空它们关联的 AG 记录！\033[0m\n"
        
        if confirm "确定要彻底删除吗?"; then
            echo -e "\033[31m----------------- 3秒后开始依次卸载 MSSQL -----------------\033[0m"
            loading 3
            
            for node in "${selected_nodes[@]}"; do
                echo -e "\033[33m\n>>> 正在删除节点: $node <<<\033[0m"
                
                # 如果同级目录下有专门的 uninstall 脚本，则调用它
                if [ -f "./uninstall_mssql.sh" ]; then
                    /bin/bash ./uninstall_mssql.sh "$node"
                else
                    # 动态使用传入的节点名 $node 作为容器名进行删除，并删除残留数据挂载目录
                    /bin/bash ./ssh.sh "$node" "docker stop $node 2>/dev/null; docker rm -v $node 2>/dev/null; rm -rf /data/mssql 2>/dev/null"
                fi
                
                # 精确删除 in.log 中的记录
                sed -i "/^$node$/d" "$in_log"
                
                # 精确清除包含该节点的 AG 记录
                if [ -f "./ag/ag.log" ]; then
                    sed -i "/\b$node\b/d" ./ag/ag.log
                fi
                
                echo -e "\033[32m节点 $node 清理完毕。\033[0m"
            done
            
            echo -e "\n\033[32m所选节点的 MSSQL 卸载及记录清理流程结束。\033[0m\n"
            loading 3
            return
        else
            pause_and_return "已取消操作。"
        fi
    done
}

# 8. 还原数据库 (执行外部脚本)
run_restore_db() {
    clear
    echo -e "------------------ 还原/清理数据库 ------------------------\n"
    if [ ! -f "./restore_db.sh" ]; then
        pause_and_return "未找到 restore_db.sh 脚本，请确保该文件与 menu.sh 在同一目录下！"
        return
    fi

    if confirm "确定要启动【数据库还原与清理】工具 (restore_db.sh) 吗?"; then
        echo -e "\033[32m----------------- 启动脚本 -----------------\033[0m"
        /bin/bash ./restore_db.sh
        pause_and_return "操作结束，按任意键返回主菜单..."
    else
        pause_and_return "已取消。"
    fi
}

# 9. 创建/同步用户 (执行外部脚本)
run_auth_sync_user() {
    clear
    echo -e "------------------ 创建/同步数据库用户 ------------------------\n"
    if [ ! -f "./auth_sync_user.sh" ]; then
        pause_and_return "未找到 auth_sync_user.sh 脚本，请确保该文件与 menu.sh 在同一目录下！"
        return
    fi

    if confirm "确定要执行【创建用户并同步】配置脚本 (auth_sync_user.sh) 吗?"; then
        echo -e "\033[32m----------------- 启动脚本 -----------------\033[0m"
        /bin/bash ./auth_sync_user.sh
        pause_and_return "用户配置操作结束，按任意键返回主菜单..."
    else
        pause_and_return "已取消。"
    fi
}

# ================= 主控制流程 =================

# 菜单列表已扩充
menu_items=(
    "部署 MSSQL" 
    "创建 AG 组" 
    "添加副本" 
    "加入 AG 组 (DB加入)" 
    "退出 AG 组 (DB退出)" 
    "删除指定副本" 
    "彻底删除可用性组(AG)" 
    "删除 MSSQL (卸载)" 
    "还原 DB"              # 新增索引 8
    "创建用户"            # 新增索引 9
    "退出脚本"            # 索引顺延至 10
)

while true; do
    clear
    echo -e "\033[36m================== 部署 MSSQL 及创建高可用 AG ==================\033[0m\n"
    
    for i in "${!menu_items[@]}"; do
        echo -e "\t[$i] ${menu_items[$i]}"
    done
    echo ""
    
    read -p "请选择菜单编号 (0-$((${#menu_items[@]}-1))): " opt

    case "$opt" in
        0) deploy_mssql ;;
        1) create_ag ;;
        2) add_replica ;;
        3) manage_db_in_ag "add" ;;    
        4) manage_db_in_ag "remove" ;; 
        5) remove_replica ;;
        6) drop_ag ;;
        7) remove_mssql ;;
        8) run_restore_db ;;           # 调用还原脚本
        9) run_auth_sync_user ;;       # 调用创建用户脚本
        10) 
            echo -e "\tBye!"
            exit 0 
            ;;
        *)
            echo -e "\033[31m无效选择，请重新输入。\033[0m"
            loading 2
            ;;
    esac
done