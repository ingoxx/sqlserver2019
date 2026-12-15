#!/bin/bash

declare -A mssql
servers=$1

if [ $# != 1 ];then
	echo "usage:hostname"
	exit 1
fi

mssql=(
        [mssql-1]="./dockercompose/1.sh" \
		[mssql-2]="./dockercompose/2.sh" \
		[mssql-3]="./dockercompose/3.sh" \
		[mssql-4]="./dockercompose/4.sh" \
)

for s in $servers
	do
		op=${mssql[$s]}
		if [[ ! "$op" ]];then
			echo "$s 不存在!!"
			continue
		fi
		/bin/bash ./ssh.sh "$s" "mkdir -p /root/db/docker/dockercompose"
		/bin/bash ./scp.sh "$s" "$op" /root/db/docker/dockercompose/
		/bin/bash ./ssh.sh "$s" "cd /root/db/docker/dockercompose && /bin/bash ${op##*/}"
	done


