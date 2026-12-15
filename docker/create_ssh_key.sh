#!/bin/bash
#desc：创建ssh key

DB_KEY_DIR="/root/db/docker/pem/mssql.pem"
DEFAULT_SSH_KEY_DIR="/root/.ssh"
AUTH_FILE="authorized_keys"
PRIVATE_KEY="id_rsa"
PUBLIC_KEY="id_rsa.pub"
EXP_SCRIPT="auto_create_ssh_key.exp"
EXP_BIN="/usr/bin/expect"

if [ ! -f "$EXP_BIN" ];then
	apt update -y && apt install expect -y
fi

if [ ! -f "$EXP_SCRIPT" ];then
	echo "$EXP_SCRIPT脚本不存在，或没有放在当前目录：$(pwd)"
	exit 1
fi

chmod +x $EXP_SCRIPT

./$EXP_SCRIPT

if [[ -s "$DEFAULT_SSH_KEY_DIR/$PRIVATE_KEY" ]] && [[ -s "$DEFAULT_SSH_KEY_DIR/$PUBLIC_KEY" ]];then
	cat $DEFAULT_SSH_KEY_DIR/$PUBLIC_KEY >> $DEFAULT_SSH_KEY_DIR/$AUTH_FILE
else
	echo "创建ssh key失败，请检查"
	exit 1
fi


if [ -f "$DB_KEY_DIR" ];then
	\cp "$DEFAULT_SSH_KEY_DIR/$PRIVATE_KEY" $DB_KEY_DIR
fi

echo "############# ssh key创建完成 ##############"

