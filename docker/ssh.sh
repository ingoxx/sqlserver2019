#!/bin/bash
source ./val.sh

server=$1
cmd=$2

if [ $# != 2 ];then
	echo "usage:参数1:aaa 参数2:df -Th"
	exit 1
fi

if [ ! -f "$PEM" ];then
	echo "请先上传秘钥"
	exit 1
fi

for s in $server
	do
		echo "################################## $s ###################################"
		ssh -p "$PORT" -i "$PEM" "$USER@$s" "$cmd"
	done

