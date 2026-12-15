#!/bin/bash
set -e

# 1. 检查是否传递了目标目录参数
if [ -z "$1" ]; then
    echo "【错误】请提供目标目录作为参数！"
    echo "用法示例: $0 /opt"
    exit 1
fi

DEST_DIR="$1"

# 检查目标目录是否存在，不存在则自动创建
if [ ! -d "$DEST_DIR" ]; then
    echo "目标目录 $DEST_DIR 不存在，正在自动创建..."
    mkdir -p "$DEST_DIR"
fi

# 获取目标目录的绝对路径（防止后面 cd 切换目录后相对路径失效）
DEST_DIR="$(cd "$DEST_DIR" && pwd)"

# 获取当前脚本所在目录并切换过去
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$BASE_DIR"

# 用于记录成功复制的文件
declare -a COPIED_FILES=()

echo "================ 开始查找并复制最新 .bak 文件 ================"

# 遍历当前目录下所有以 MG 开头的目录
root@mssql-1:/nas/us/db-1/ClusterAG# cat bak.sh 
#!/bin/bash
set -e

# 1. 检查是否传递了目标目录参数
if [ -z "$1" ]; then
    echo "【错误】请提供目标目录作为参数！"
    echo "用法示例: $0 /opt"
    exit 1
fi

DEST_DIR="$1"

# 检查目标目录是否存在，不存在则自动创建
if [ ! -d "$DEST_DIR" ]; then
    echo "目标目录 $DEST_DIR 不存在，正在自动创建..."
    mkdir -p "$DEST_DIR"
fi

# 获取目标目录的绝对路径（防止后面 cd 切换目录后相对路径失效）
DEST_DIR="$(cd "$DEST_DIR" && pwd)"

# 获取当前脚本所在目录并切换过去
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$BASE_DIR"

# 用于记录成功复制的文件
declare -a COPIED_FILES=()

echo "================ 开始查找并复制最新 .bak 文件 ================"

# 遍历当前目录下所有以 MG 开头的目录
for dir in MG*/; do
    # 避免没有匹配到目录的情况
    [ -d "$dir" ] || continue

    # 去掉末尾的斜杠，例如 MGActivity/ -> MGActivity
    DIR_NAME="${dir%/}"
    FULL_PATH="${DIR_NAME}/FULL"

    if [ -d "$FULL_PATH" ]; then
        # 寻找该 FULL 目录下最新的一个 .bak 文件 (按修改时间倒序取第一个)
        LATEST_BAK=$(ls -t "$FULL_PATH"/*.bak 2>/dev/null | head -n 1 || true)

        if [ -n "$LATEST_BAK" ] && [ -f "$LATEST_BAK" ]; then
            # 目标文件路径：直接命名为 目标目录/MGxxx.bak
            TARGET_FILE="${DEST_DIR}/${DIR_NAME}.bak"

            echo "正在复制: $LATEST_BAK -> $TARGET_FILE"
            cp -f "$LATEST_BAK" "$TARGET_FILE"

            # 记录已复制的新文件
            COPIED_FILES+=("$TARGET_FILE")
        else
            echo "【警告】目录 $FULL_PATH 下未找到任何 .bak 文件"
        fi
    else
        echo "【跳过】$DIR_NAME 下未找到 FULL 目录"
    fi
done

# 判断是否有成功复制的文件
if [ ${#COPIED_FILES[@]} -eq 0 ]; then
    echo "未找到任何可复制的 .bak 文件，退出。"
    exit 1
fi

echo "================ 处理完成 ================"
echo "已成功将 ${#COPIED_FILES[@]} 个 .bak 文件复制到 $DEST_DIR："
ls -lh "${COPIED_FILES[@]}"