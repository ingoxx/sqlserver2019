#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$ROOT_DIR"

printf '%s\n' '=============================================='
printf '%s\n' ' SQL Server 2019 高可用部署方案'
printf '%s\n' '=============================================='
printf '%s\n' '  [1] Docker 方案（调用现有 init.sh）'
printf '%s\n' '  [2] Ubuntu 20.04 裸机方案'
read -r -p '请选择部署方案 [1-2]: ' choice

case "$choice" in
    1) exec /bin/bash ./docker/init.sh ;;
    2) exec /bin/bash ./baremetal/install.sh ;;
    *) printf '%s\n' '无效选择，未执行部署。' >&2; exit 1 ;;
esac