#!/bin/bash

# =====================================================================
# 脚本名称: multi_mount.sh
# 作用: 扫描并列出空闲磁盘，交互式/传参式精准挂载到指定目录
# 使用方法: 
#   1. 交互模式: sudo bash multi_mount.sh
#   2. 传参模式: sudo bash multi_mount.sh <磁盘设备名> <挂载路径> [-y]
# =====================================================================

# 检查是否以 root 权限运行
if [ "$EUID" -ne 0 ]; then
    echo "错误：请以 root 权限运行此脚本（可使用 sudo bash）。"
    exit 1
fi

# ================= 1. 扫描空闲磁盘函数 =================
scan_free_disks() {
    # 定位系统根盘，防止误操作
    ROOT_DEV=$(df / | tail -n1 | awk '{print $1}')
    REAL_ROOT_DEV=$(readlink -f "$ROOT_DEV")
    ROOT_DISK=$(lsblk -no PKNAME "$REAL_ROOT_DEV" 2>/dev/null | head -n1)
    if [ -z "$ROOT_DISK" ]; then
        ROOT_DISK=$(echo "$REAL_ROOT_DEV" | sed -E 's/p?[0-9]+$//' | sed 's|/dev/||')
    fi

    # 扫描物理/虚拟磁盘
    ALL_DISKS=$(lsblk -dno NAME,TYPE | awk '$2=="disk" {print $1}')

    CANDIDATES=""
    for disk in $ALL_DISKS; do
        # 排除系统盘
        if [ "$disk" = "$ROOT_DISK" ] || [ "/dev/$disk" = "$REAL_ROOT_DEV" ]; then
            continue
        fi
        # 排除回环和光驱设备
        if [[ "$disk" =~ ^(loop|sr|ram|fd) ]]; then
            continue
        fi
        # 排除已被挂载的磁盘或分区
        MOUNT_COUNT=$(lsblk -no MOUNTPOINT "/dev/$disk" | grep -v '^$' | wc -l)
        if [ "$MOUNT_COUNT" -eq 0 ]; then
            CANDIDATES="$CANDIDATES /dev/$disk"
        fi
    done
    echo "$CANDIDATES"
}

# 获取空闲磁盘列表并转换为数组
CANDIDATES=$(scan_free_disks)
if [ -z "$CANDIDATES" ]; then
    echo "未检测到任何未挂载的空闲数据盘。程序退出。"
    exit 0
fi

read -r -a DISK_ARRAY <<< "$CANDIDATES"
NUM_DISKS=${#DISK_ARRAY[@]}

# ================= 2. 显示空闲磁盘表格 =================
show_free_disks() {
    echo -e "\n=================== 当前系统空闲磁盘列表 ==================="
    printf "%-6s %-15s %-10s %-20s\n" "序号" "设备路径" "磁盘容量" "磁盘型号"
    echo "------------------------------------------------------------"
    local i=1
    for disk in "${DISK_ARRAY[@]}"; do
        local size=$(lsblk -dno SIZE "$disk" 2>/dev/null || echo "未知")
        local model=$(lsblk -dno MODEL "$disk" 2>/dev/null || echo "未知")
        printf "%-6d %-15s %-10s %-20s\n" "$i" "$disk" "$size" "$model"
        i=$((i+1))
    done
    echo "------------------------------------------------------------"
}

# ================= 3. 解析和验证运行模式 =================
TARGET_DISK=""
MOUNT_PATH=""
FORCE=false

if [ $# -eq 0 ]; then
    # 【交互模式】
    show_free_disks

    # 选择磁盘
    while true; do
        read -p "请选择要操作的磁盘序号 [1-$NUM_DISKS] (输入 q 退出): " choice
        if [ "$choice" = "q" ] || [ "$choice" = "Q" ]; then
            echo "操作已取消。"
            exit 0
        fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$NUM_DISKS" ]; then
            TARGET_DISK="${DISK_ARRAY[$((choice-1))]}"
            break
        fi
        echo "输入无效，请输入表格中对应的数字序号。"
    done

    # 输入挂载目录
    while true; do
        read -p "请输入该磁盘 ($TARGET_DISK) 的挂载路径 (例如 /data): " MOUNT_PATH
        if [[ "$MOUNT_PATH" =~ ^/[^[:space:]]+$ ]]; then
            break
        fi
        echo "错误：路径必须以 '/' 开头且不能包含空格，请重新输入。"
    done

    # 二次确认
    read -p "确定将磁盘 $TARGET_DISK 格式化并挂载到 $MOUNT_PATH 吗？数据将被清除！(y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "操作已取消。"
        exit 0
    fi

else
    # 【命令行传参模式】
    TARGET_DISK="$1"
    MOUNT_PATH="$2"
    if [ "$3" = "-y" ] || [ "$3" = "--force" ]; then
        FORCE=true
    fi

    # 规范化磁盘路径输入（支持 sdb 或 /dev/sdb）
    if [[ ! "$TARGET_DISK" =~ ^/dev/ ]]; then
        TARGET_DISK="/dev/$TARGET_DISK"
    fi

    # 校验指定的磁盘是否确实属于空闲盘
    is_free=false
    for disk in "${DISK_ARRAY[@]}"; do
        if [ "$disk" = "$TARGET_DISK" ]; then
            is_free=true
            break
        fi
    done

    if [ "$is_free" = false ]; then
        echo "错误：磁盘 '$TARGET_DISK' 不是空闲盘，或已被挂载，或不存在！"
        show_free_disks
        exit 1
    fi

    # 校验路径格式
    if [[ ! "$MOUNT_PATH" =~ ^/[^[:space:]]+$ ]]; then
        echo "错误：挂载路径 '$MOUNT_PATH' 格式不正确（必须以 '/' 开头且无空格）。"
        exit 1
    fi

    if [ "$FORCE" = false ]; then
        read -p "确定将磁盘 $TARGET_DISK 格式化并挂载到 $MOUNT_PATH 吗？数据将被清除！(y/N): " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "操作已取消。"
            exit 0
        fi
    fi
fi

# ================= 4. 磁盘格式化与挂载执行 =================

# 4.1 创建挂载目录
if [ ! -d "$MOUNT_PATH" ]; then
    echo "正在创建挂载点: $MOUNT_PATH"
    mkdir -p "$MOUNT_PATH"
fi

# 4.2 格式化为 ext4
echo "正在将 $TARGET_DISK 格式化为 ext4 文件系统..."
if ! mkfs.ext4 -F "$TARGET_DISK"; then
    echo "错误：格式化磁盘失败！"
    exit 1
fi

# 4.3 获取新生成的 UUID
UUID=$(blkid -s UUID -o value "$TARGET_DISK")
if [ -z "$UUID" ]; then
    echo "错误：无法获取该磁盘的 UUID，无法配置开机自启！"
    exit 1
fi

# 4.4 配置 fstab
if grep -q "[[:space:]]$MOUNT_PATH[[:space:]]" /etc/fstab; then
    echo "警告：/etc/fstab 中已存在挂载路径 $MOUNT_PATH，跳过写入，避免冲突。"
else
    echo "正在配置开机自动挂载..."
    echo "UUID=$UUID $MOUNT_PATH ext4 defaults,nofail 0 2" >> /etc/fstab
fi

# 4.5 挂载
echo "正在执行挂载操作..."
if ! mount -a; then
    # 如果 mount -a 遇到其他问题，强制单独挂载一次
    mount "$TARGET_DISK" "$MOUNT_PATH"
fi

# 4.6 挂载验证
if mountpoint -q "$MOUNT_PATH"; then
    echo "================ 磁盘挂载成功！ ================"
    df -h "$MOUNT_PATH"
else
    echo "错误：挂载验证失败，请手动排查。"
    exit 1
fi